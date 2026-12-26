% mglReadCommandResults: Read a results struct for Mgl Metal commands.
%
%      usage: results = mglReadCommandResults(socketInfo, ackTime, setupTime, commandCount)
%         by: Benjamin Heasly
%       date: 01/19/2024
%  copyright: (c) 2006 Justin Gardner, Jonas Larsson (GPL see mgl/COPYING)
%    purpose: Read a results struct for Mgl Metal commands.
%      usage: results = mglReadCommandResults(socketInfo, ackTime, setupTime, commandCount)
%
% Inputs:
%
%   socketInfo:     array of socket info structs as from
%                   mglSocketCreateClient() or mgl.activeSockets
%   ackTime:        optional array of ack times previously collected
%                   from from Mgl Metal, to include with other results.
%   setupTime:      optional array of setup times previously collected, to
%                   include with other results.
%   commandCount:   optional number of processed commands expected from Mgl
%                   Metal -- defaults to 1 but may be more following a
%                   command batch.
%
% Output:
%
%   results:        struct array with fields describing command results
%                   including:
%                       - commandCode, success
%                       - ackTime: an element of the given ackTime
%                       - setupTime: an element of the given setupTime
%                       - processedTime: completion timestamp reported by
%                         Mgl Metal, negative on error
%                       - frameNumber: number of the presented frame a
%                         flush ended (0 when none)
%                       - presentationTarget: when the system intended to
%                         show that frame (0 when unknown)
%                       - presentationMeasured: when it was actually
%                         shown, if that arrived with this reply (NaN
%                         otherwise, 0 when macOS did not show it). After a
%                         batch, every frame has it; after a single flush
%                         it arrives with a later reply, so it is NaN.
%                       - drawablePresented: presentationMeasured when
%                         known, otherwise presentationTarget
%                       - drawableAcquired, vertexStart, vertexEnd,
%                         fragmentStart, fragmentEnd: only with detailed
%                         results on (mglMetalSetResultsDetail), in
%                         seconds comparable to mglGetSecs; 0 otherwise
%
%                   The results struct array will have one element per
%                   command and per socket, ie size will be
%                   [commandCount, numel(socketInfo)]
%
% This function only reads generic results that Mgl Metal returns for all
% commands, including command code, success or failure status, and several
% timestamps.
%
% This function does not read command-specific query results.  Individual
% commands that expect query results should read those first, before
% calling this function to read in the generic results.
%
% One goal of this function is to present Mgl Metal command results in a
% consistent format across different situations including single command
% executions, batches of commands, and connections to multiple Mgl Metal
% instances.
%
% Another goal is to make it easier to make changes in how Mgl Metal
% reports command results.  Instead of having to modify every Matlab
% function that talks to Mgl Metal, we should only have to modify this
% function to reflect the modified results in its struct array format.
function results = mglReadCommandResults(socketInfo, ackTime, setupTime, commandCount)

if nargin < 4 || isempty(commandCount)
    commandCount = 1;
end

if nargin < 3 || isempty(setupTime)
    setupTime = 0;
end

if nargin < 2 || isempty(ackTime)
    ackTime = 0;
end

% Read results one field at a time, across all commands and sockets
% (format mglProtocolVersion 2, see sendResults in mglCommandInterface.swift).
resultSize = [commandCount, numel(socketInfo)];
commandCode = reshape(mglSocketRead(socketInfo, 'uint16', commandCount), resultSize);
success = reshape(mglSocketRead(socketInfo, 'uint32', commandCount), resultSize);
processedTime = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
frameNumber = reshape(mglSocketRead(socketInfo, 'uint32', commandCount), resultSize);
presentationTarget = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);

% Detailed results (mglMetalSetResultsDetail) add these, already in seconds.
global mgl
zeroTimes = zeros(resultSize);
drawableAcquired = zeroTimes;
vertexStart = zeroTimes;
vertexEnd = zeroTimes;
fragmentStart = zeroTimes;
fragmentEnd = zeroTimes;
if isfield(mgl, 'resultsDetail') && mgl.resultsDetail
    drawableAcquired = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
    vertexStart = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
    vertexEnd = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
    fragmentStart = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
    fragmentEnd = reshape(mglSocketRead(socketInfo, 'double', commandCount), resultSize);
end

% Each reply ends with the measured presentation times that arrived since
% the last reply, a different number per socket. Keep the ones for frames
% in this reply.
presentationMeasured = nan(resultSize);
for iSocket = 1:numel(socketInfo)
    measuredCount = double(mglSocketRead(socketInfo(iSocket), 'uint32'));
    if measuredCount > 0
        measuredFrames = mglSocketRead(socketInfo(iSocket), 'uint32', measuredCount);
        measuredTimes = mglSocketRead(socketInfo(iSocket), 'double', measuredCount);
        [isMeasured, where] = ismember(frameNumber(:, iSocket), measuredFrames(:));
        isMeasured = isMeasured & frameNumber(:, iSocket) > 0;
        presentationMeasured(isMeasured, iSocket) = measuredTimes(where(isMeasured));
    end
end

% The best presentation time known now: measured, otherwise the target.
drawablePresented = presentationTarget;
drawablePresented(frameNumber == 0) = 0;
drawablePresented(~isnan(presentationMeasured)) = presentationMeasured(~isnan(presentationMeasured));

% Deal results to a struct array of size [commandCount, numel(socketInfo)].
results = struct( ...
    'commandCode', sizeForStruct(commandCode, resultSize), ...
    'success', sizeForStruct(success, resultSize), ...
    'ackTime', sizeForStruct(ackTime, resultSize), ...
    'setupTime', sizeForStruct(setupTime, resultSize), ...
    'processedTime', sizeForStruct(processedTime, resultSize), ...
    'frameNumber', sizeForStruct(frameNumber, resultSize), ...
    'presentationTarget', sizeForStruct(presentationTarget, resultSize), ...
    'presentationMeasured', sizeForStruct(presentationMeasured, resultSize), ...
    'vertexStart', sizeForStruct(vertexStart, resultSize), ...
    'vertexEnd', sizeForStruct(vertexEnd, resultSize), ...
    'fragmentStart', sizeForStruct(fragmentStart, resultSize), ...
    'fragmentEnd', sizeForStruct(fragmentEnd, resultSize), ...
    'drawableAcquired', sizeForStruct(drawableAcquired, resultSize), ...
    'drawablePresented', sizeForStruct(drawablePresented, resultSize));

% Convert x to something we can pass to struct():
%   - a cell array of the expected size
%   - a scalar that can be automatically expanded
function x = sizeForStruct(x, resultSize)
if numel(x) == 1
    return
end
x = num2cell(reshape(x, resultSize));