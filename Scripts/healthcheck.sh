#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$ROOT/Configs/.env" ]; then
  set -a
  . "$ROOT/Configs/.env"
  set +a
fi

curl -fsS "http://127.0.0.1:${HDW_QA_API_PORT:-8080}/health" >/dev/null && echo "qa-api ok" || echo "qa-api unavailable"
curl -fsS "http://127.0.0.1:${HDW_RAG_PORT:-8001}/health" >/dev/null && echo "rag ok" || echo "rag unavailable"
curl -fsS "http://127.0.0.1:${HDW_MINERU_PORT:-8002}/health" >/dev/null && echo "mineru ok" || echo "mineru unavailable"
curl -fsS "http://127.0.0.1:${HDW_NEO4J_HTTP_PORT:-7474}" >/dev/null && echo "neo4j ok" || echo "neo4j unavailable"
NEO4J_CURL_AUTH="${NEO4J_AUTH:-neo4j/change_me}"
curl -fsS -u "${NEO4J_CURL_AUTH/\//:}" -H "Content-Type: application/json" \
  -d '{"statements":[{"statement":"RETURN 1"}]}' \
  "http://127.0.0.1:${HDW_NEO4J_HTTP_PORT:-7474}/db/neo4j/tx/commit" >/dev/null \
  && echo "neo4j tx ok" || echo "neo4j tx unavailable"
WEBUI_HOST="${HDW_WEBUI_BIND:-127.0.0.1}"
[ "$WEBUI_HOST" = "0.0.0.0" ] && WEBUI_HOST="127.0.0.1"
curl -fsS "http://$WEBUI_HOST:${HDW_WEBUI_PORT:-3000}" >/dev/null && echo "webui ok" || echo "webui unavailable"
# LLM 后端有两种，探测目标不同（HDW_LLM_MODE）：
#   offline → 本机 llama，绑在 HDW_LLAMA_HOST 上（默认 0.0.0.0；有的部署只绑
#             docker 网桥的网关地址），所以探测地址要跟着它走，**不能写死 127.0.0.1**。
#   online  → 云端 API。此时**不能拿本地 llama 的存活性当"llm ok"**：本机没有够用的卡时
#             llama 可能是停着的，而问答照样能用；反过来它也可能在 CPU 上"活着"却慢到没意义
#             （实测 2 tok/s）。只探端点可达，不带密钥 —— 401/404 都算可达，5xx 才算出事。
if [ "${HDW_LLM_MODE:-offline}" = "online" ]; then
  LLM_PROBE_URL="${HDW_ONLINE_LLM_BASE_URL:-https://api.deepseek.com}"
  LLM_PROBE_URL="${LLM_PROBE_URL%/}"
  LLM_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$LLM_PROBE_URL" 2>/dev/null || echo 000)"
  if [ "$LLM_CODE" != "000" ] && [ "${LLM_CODE:0:1}" != "5" ]; then
    echo "llm ok (online: ${HDW_ONLINE_LLM_MODEL:-?})"
  else
    echo "llm unavailable (online $LLM_PROBE_URL → $LLM_CODE)"
  fi
else
  LLM_PROBE_HOST="${HDW_LLAMA_HOST:-127.0.0.1}"
  [ "$LLM_PROBE_HOST" = "0.0.0.0" ] && LLM_PROBE_HOST="127.0.0.1"
  # 本地 llama 若开了 --api-key（与公网 /LLM-API/ 共用同一服务的部署），
  # /v1/models 要带 Authorization，否则一直是 401 → 误报 llm unavailable。
  LLM_PROBE_URL="http://${LLM_PROBE_HOST}:${HDW_LLAMA_PORT:-1919}/v1/models"
  if [ -n "${HDW_LOCAL_LLM_API_KEY:-}" ]; then
    curl -fsS -H "Authorization: Bearer ${HDW_LOCAL_LLM_API_KEY}" "$LLM_PROBE_URL" >/dev/null && echo "llm ok" || echo "llm unavailable"
  else
    curl -fsS "$LLM_PROBE_URL" >/dev/null && echo "llm ok" || echo "llm unavailable"
  fi
fi
