% mglMetalSetResultsDetail: Turn detailed mglMetal command results on or off.
%
%        $Id$
%      usage: results = mglMetalSetResultsDetail(detail, socketInfo)
%         by: justin gardner
%       date: 12/26/2026
%  copyright: (c) 2006 Justin Gardner, Jonas Larsson (GPL see mgl/COPYING)
%    purpose: Detailed results add drawableAcquired and the GPU vertex and
%             fragment stage times to every command result, in seconds
%             comparable to mglGetSecs (mglMetal converts the GPU times).
%             Collecting the GPU times costs a timestamp readback each
%             frame, so they are off by default and meant for profiling.
%             With them off, those fields of the results are 0.
%
%             detail: true to turn them on, false (default) to turn them off.
%
%      usage:
%             mglOpen();
%             mglMetalSetResultsDetail(true);
%             results = mglFlush()
%             mglMetalSetResultsDetail(false);
function results = mglMetalSetResultsDetail(detail, socketInfo)

if nargin < 1 || isempty(detail)
    detail = false;
end

global mgl
if nargin < 2 || isempty(socketInfo)
    socketInfo = mgl.activeSockets;
end

% The reply to this command already has the new layout, so set the flag the
% reader uses before reading it.
mglSocketWrite(socketInfo, socketInfo(1).command.mglSetResultsDetail);
ackTime = mglSocketRead(socketInfo, 'double');
mglSocketWrite(socketInfo, uint32(logical(detail)));
mgl.resultsDetail = logical(detail);
results = mglReadCommandResults(socketInfo, ackTime);
