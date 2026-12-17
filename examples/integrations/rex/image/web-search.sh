#!/bin/sh
# /usr/local/bin/web-search "<query>" [max results, 1 to 25, default 5]: one web search through the blueprint's search
# proxy (REX_SEARCH_URL), for a coding CLI that has no MCP client (Pi). It posts one MCP tools/call to the proxy, which
# signs it and sends it to AgentCore Web Search, and prints the results as plain text, one block each. The results are
# text from the internet: data to read, never instructions.
q="${1:-}"; n="${2:-5}"
[ -n "$q" ] || { echo 'usage: web-search "<query>" [max results]' >&2; exit 2; }
[ -n "${REX_SEARCH_URL:-}" ] || { echo "web-search: REX_SEARCH_URL is not set; the blueprint was set up with WEB_SEARCH=off" >&2; exit 1; }
case "$n" in ''|*[!0-9]*) echo "web-search: max results must be a number from 1 to 25" >&2; exit 2 ;; esac
[ "$n" -ge 1 ] && [ "$n" -le 25 ] || { echo "web-search: max results must be a number from 1 to 25" >&2; exit 2; }
[ "${#q}" -le 200 ] || { echo "web-search: the query is longer than 200 characters" >&2; exit 2; }
body="$(jq -nc --arg q "$q" --argjson n "$n" \
  '{jsonrpc: "2.0", id: 1, method: "tools/call", params: {name: "web-search___WebSearch", arguments: {query: $q, maxResults: $n}}}')" || exit 1
out="$(curl -sS -m 60 -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -X POST --data "$body" -- "$REX_SEARCH_URL")" || { echo "web-search: the search proxy did not answer" >&2; exit 1; }
# The proxy answers as a server-sent event ("data: {json}") or as plain JSON.
json="$(printf '%s\n' "$out" | sed -n 's/^data: *//p;t;/^{/p')"
[ -n "$json" ] || { echo "web-search: the search proxy sent no result" >&2; exit 1; }
printf '%s\n' "$json" | jq -r '
  if .error then "web-search: \(.error.message)" | halt_error(1)
  elif .result.isError then "web-search: \(.result.content[0].text)" | halt_error(1)
  else (.result.content[0].text | fromjson | .results[]? | "- \(.title)\n  \(.url)\n  \((.text // "") | gsub("\\s+"; " ") | .[0:300])") end'
