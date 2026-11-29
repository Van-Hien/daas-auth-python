-- perf-load.lua: the requests and the result file for wrk, used by perf-load.sh.
--
-- perf-load.sh passes everything in environment variables, so the token never
-- appears on a command line:
--   PERF_METHOD     GET (token check) or POST (login)
--   PERF_TOKEN      the bearer token, for GET
--   PERF_BODY_FILE  the URL-encoded login form, for POST
--   PERF_OUT        where done() writes its one line
--
-- "Connection: close" makes wrk open a new connection for every request, as
-- Quart and nginx do, and as the curl runs do.

local method = os.getenv("PERF_METHOD") or "GET"
local token = os.getenv("PERF_TOKEN") or ""
local body_file = os.getenv("PERF_BODY_FILE") or ""
local out = os.getenv("PERF_OUT")

wrk.method = method
wrk.headers["Connection"] = "close"
if token ~= "" then
  wrk.headers["Authorization"] = "Bearer " .. token
end
if body_file ~= "" then
  local f = assert(io.open(body_file, "rb"))
  wrk.body = f:read("*a")
  f:close()
  wrk.headers["Content-Type"] = "application/x-www-form-urlencoded"
end

-- One line for perf-load.sh's parse.py:
--   requests duration_us connect read write status timeout mean p50 p95 p99
-- requests: completed answers; status: answers with a status above 399;
-- times in ms. wrk keeps its latencies in a histogram, so the percentiles are its own.
function done(summary, latency, requests)
  local e = summary.errors
  local f = assert(io.open(out, "w"))
  f:write(string.format("%d %d %d %d %d %d %d %.3f %.3f %.3f %.3f\n",
    summary.requests, summary.duration, e.connect, e.read, e.write, e.status, e.timeout,
    latency.mean / 1000, latency:percentile(50) / 1000,
    latency:percentile(95) / 1000, latency:percentile(99) / 1000))
  f:close()
end
