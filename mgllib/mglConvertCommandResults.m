% mglConvertCommandResults: Convert GPU result timestamps to CPU time.
%
%      usage: results = mglConvertCommandResults(results, cpuBefore, gpuBefore, cpuAfter, gpuAfter)
%         by: Benjamin Heasly
%       date: 01/30/2024
%  copyright: (c) 2006 Justin Gardner, Jonas Larsson (GPL see mgl/COPYING)
%    purpose: Convert GPU results timestamps to CPU time
%      usage: results = mglConvertCommandResults(results, cpuBefore, gpuBefore, cpuAfter, gpuAfter)
%
% This function aligns GPU timestamps to CPU time, following the
% interpolation strategy discussed in Apple's Metal docs here:
% https://developer.apple.com/documentation/metal/gpu_counters_and_counter_sample_buffers/converting_gpu_timestamps_into_cpu_time
%
% Inputs:
%
%   results:    struct array with command results, as from
%               mglReadCommandResults()
%   cpuBefore:  a CPU timestamp preceeding results, as from
%               mglMetalSampleTimestamps()
%   gpuBefore:  a GPU timestamp preceeding results, as from
%               mglMetalSampleTimestamps()
%   cpuAfter:   a CPU timestamp following results, as from
%               mglMetalSampleTimestamps()
%   gpuAfter:   a GPU timestamp following results, as from
%               mglMetalSampleTimestamps()
%
% Output:
%
%   results:    the same results struct give, with GPU timestamps converted
%               to values comparable to CPU timestamps and mglGetSecs().
%
% Example:
%
% mglOpen()
% [cpuBefore, gpuBefore] = mglMetalSampleTimestamps();
% results = mglFlush()
% [cpuAfter, gpuAfter] = mglMetalSampleTimestamps();
% results2 = mglConvertCommandResults(results, cpuBefore, gpuBefore, cpuAfter, gpuAfter)
%
% mglMetal now reports the GPU stage times already converted to seconds
% comparable to mglGetSecs (with detailed results on, see
% mglMetalSetResultsDetail), so this function returns the results unchanged.
% It is kept so that existing code calling it keeps working.
function results = mglConvertCommandResults(results, cpuBefore, gpuBefore, cpuAfter, gpuAfter)
