// Only return operational metadata. Payloads, headers and URLs can contain PII.
export function errorMetadata(entry) {
  const log = entry.logName?.split("/logs/")[1];
  const audit = log?.startsWith("cloudaudit.googleapis.com");
  const status = entry.protoPayload?.status;
  return {
    timestamp: entry.timestamp,
    severity: entry.severity,
    service: entry.resource?.labels?.service_name ?? entry.resource?.labels?.function_name ?? "unknown",
    insertId: entry.insertId,
    source: audit ? "audit" : entry.httpRequest ? "http" :
      log?.startsWith("run.googleapis.com%2Fvarlog") ? "system" : "application",
    method: audit ? entry.protoPayload?.methodName : undefined,
    rpcCode: audit ? status?.code : undefined,
    quota: audit ? /quota|rate limit/i.test(status?.message ?? "") : undefined,
    httpStatus: entry.httpRequest?.status,
  };
}

// Cloud Logging applies a separate per-minute quota to reads. Retry a
// throttled page once without replaying previously aggregated entries.
export async function readLogPage(listPage, filter, token,
    wait = ms => new Promise(resolve => setTimeout(resolve, ms))) {
  try {
    return await listPage(filter, token);
  } catch (error) {
    const throttled = [error, error?.original, error?.original?.original]
      .some(cause => cause?.status === 429);
    if (!throttled) throw error;
    await wait(65000);
    return listPage(filter, token);
  }
}

export async function scanPages(listPage, filter, visit, limit = 10) {
  let token;
  for (let page = 0; page < limit; page++) {
    const data = await readLogPage(listPage, filter, token);
    for (const entry of data.entries ?? []) visit(entry);
    token = data.nextPageToken;
    if (!token) return true;
  }
  return false;
}

export function requestSummary(requests) {
  const statuses = {};
  const times = [];
  let invalidLinkChecks = 0;
  for (const request of requests) {
    const key = Number.isInteger(request?.status) ? request.status : "unknown";
    statuses[key] = (statuses[key] ?? 0) + 1;
    if (key === 404 && request.invalidLinkCheck === true) invalidLinkChecks++;
    const latency = request?.latency;
    if (/^\d+(\.\d+)?s$/.test(latency)) times.push(Number(latency.slice(0, -1)) * 1000);
  }
  times.sort((a, b) => a - b);
  const percentile = p => times.length ? Math.round(times[Math.ceil(times.length * p) - 1]) : null;
  return {count: requests.length, statuses, invalidLinkChecks, measured: times.length,
    p50Ms: percentile(0.5), p95Ms: percentile(0.95),
    serverErrors: requests.filter(r => r?.status >= 500 && r.status < 600).length};
}

export function requestMetrics(request) {
  const path = URL.canParse(request?.requestUrl) ? new URL(request.requestUrl).pathname : '';
  return {status: request?.status, latency: request?.latency,
    invalidLinkCheck: ['/cv/view/invalid', '/passport/view/invalid', '/v/invalid'].includes(path)};
}
