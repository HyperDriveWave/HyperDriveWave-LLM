from __future__ import annotations

import os
from pathlib import Path


class Settings:
    llm_mode = os.getenv("HDW_LLM_MODE", "offline").lower()
    local_llm_base_url = os.getenv(
        "HDW_LOCAL_LLM_BASE_URL",
        os.getenv("HDW_LLM_BASE_URL", "http://localhost:8000/v1"),
    )
    local_llm_model = os.getenv("HDW_LOCAL_LLM_MODEL", "qwen3.8-27b")
    online_llm_base_url = os.getenv(
        "HDW_ONLINE_LLM_BASE_URL",
        "https://api.deepseek.com",
    )
    online_llm_model = os.getenv("HDW_ONLINE_LLM_MODEL", "deepseek-flash")
    online_llm_api_key = os.getenv("HDW_ONLINE_LLM_API_KEY", "")
    # 单次生成的**总时限**，不是「每次读」的超时。llama 走的是非流式
    # （LLM_API/client.py 的 "stream": False），实测响应头要等整段生成结束
    # 才发（time_starttransfer == time_total），所以 httpx 的 read timeout
    # 覆盖的是整段生成。并发时（llama 4 个槽位，WebUI 与对外 API 共享）
    # 单次耗时会翻几倍，这个值要留够。
    llm_timeout = float(os.getenv("HDW_LLM_TIMEOUT", "120"))
    # 单次生成的输出上限，**按模式分档**（见下面的 local_llm_max_tokens）。
    # 这个键指的是**在线**那一档：deepseek-flash 能吃很大（1M 上下文 / 384k 输出），
    # 而 8192 会把一份长材料答卷切成两半、多跑一轮"重发整个提示词 + 接着写"。
    # 注意用 `or` 而不是 getenv 的默认值：compose 把一个没配的键透传成**空串**时，
    # `int("")` 会直接抛异常。`os.getenv(...) or "1536"` 对「未设置」和「空串」都安全。
    llm_max_tokens = int(os.getenv("HDW_LLM_MAX_TOKENS") or "1536")
    # 本地那一档单独配。本地 Qwen 生成慢得多（L20 上约 60-80 t/s），
    # 给它和在线一样的上限只会让它在跑飞时烧更多时间。默认值保持原来的行为。
    local_llm_max_tokens = int(os.getenv("HDW_LOCAL_LLM_MAX_TOKENS") or "8192")
    llm_reasoning_effort = os.getenv("HDW_LLM_REASONING_EFFORT", "low")
    online_graph_top_k = int(os.getenv("HDW_ONLINE_GRAPH_TOP_K", "40"))
    local_graph_top_k = int(os.getenv("HDW_LOCAL_GRAPH_TOP_K", "10"))
    context_window_tokens = int(os.getenv("HDW_CONTEXT_WINDOW_TOKENS", "1000000"))
    local_context_window_tokens = int(
        os.getenv("HDW_LOCAL_CONTEXT_WINDOW_TOKENS", "262144")
    )
    context_compression_threshold = float(
        os.getenv("HDW_CONTEXT_COMPRESSION_THRESHOLD", "0.75")
    )
    context_compression_target = float(
        os.getenv("HDW_CONTEXT_COMPRESSION_TARGET", "0.55")
    )
    context_compression_max_tokens = int(
        os.getenv("HDW_CONTEXT_COMPRESSION_MAX_TOKENS", "2000")
    )
    # 历史相关性选留。压缩（上面三个）是**兜底**：选留之后仍然超长时才由它出手。
    # 总开关存在是为了出问题时能一键退回「全量历史」的老行为。
    history_select_enabled = os.getenv("HDW_HISTORY_SELECT", "1").strip().lower() not in {
        "0",
        "false",
        "no",
        "off",
    }
    # 历史少于这么多轮就不判断——对话刚开始时选留没有意义，白花一次调用。
    history_select_min_turns = int(os.getenv("HDW_HISTORY_SELECT_MIN_TURNS", "3"))
    # 最多把最近多少轮交给选择器。历史很长时，选择器自己的输入也会变得过大。
    history_select_max_turns = int(os.getenv("HDW_HISTORY_SELECT_MAX_TURNS", "20"))
    rag_base_url = os.getenv("HDW_RAG_BASE_URL", "http://localhost:8001").strip().rstrip("/")
    rag_remote_urls = tuple(
        url.strip().rstrip("/")
        for url in os.getenv("HDW_RAG_REMOTE_URLS", "").split(",")
        if url.strip()
    )
    rag_timeout = float(os.getenv("HDW_RAG_TIMEOUT", "60"))
    rag_connect_timeout = float(os.getenv("HDW_RAG_CONNECT_TIMEOUT", "3"))
    rag_health_timeout = float(os.getenv("HDW_RAG_HEALTH_TIMEOUT", "5"))
    neo4j_http_url = os.getenv(
        "HDW_NEO4J_HTTP_URL",
        "http://localhost:7474/db/neo4j/tx/commit",
    )
    neo4j_auth = os.getenv("NEO4J_AUTH", "neo4j/change_me")
    graph_timeout = float(os.getenv("HDW_GRAPH_TIMEOUT", "15"))
    mineru_base_url = os.getenv("HDW_MINERU_BASE_URL", "http://localhost:8002")
    # 图片转写用 MinerU 时的超时。**与摄取侧刻意不同**：parse_documents.py 里
    # 明写「MinerU may spend many minutes on large OCR PDFs; do not impose a
    # client deadline」——那是批处理，调用方是任务队列，没人在等。问答路径
    # **有用户在等**，且一次挂起的请求会占住一个 httpx 连接和一个 asyncio 任务。
    # 实测单页材料图约 17 s，180 s 留了充足余量又不至于挂死。
    mineru_timeout = float(os.getenv("HDW_MINERU_TIMEOUT", "180"))
    # MinerU 是单并发（max_concurrent_requests=1）。队列里已有任务时直接放弃
    # 这个候选，而不是排在知识库入库任务后面等几分钟——失败快、可预期。
    mineru_max_queue = int(os.getenv("HDW_VISION_MINERU_MAX_QUEUE", "1"))
    mcp_base_url = os.getenv("HDW_MCP_BASE_URL", "http://hdw-mcp:8766/mcp").strip().rstrip("/")
    # MCP 工具的读取超时。**必须大于工具内部最慢的那次抓取**：日志工具要等
    # LIEMS 门户，它自己的 read timeout 就是 30 秒。原来写死 `rag_connect_timeout + 15`
    # = 18 秒，比 LIEMS 先到，于是一次取数失败只剩下一个空消息的 ReadTimeout——
    # 工具其实已经准备好了 `liems_http_error` 和失败原因，全被切断在返回之前。
    mcp_timeout = float(os.getenv("HDW_MCP_TIMEOUT", "60"))
    model_config_path = Path(
        os.getenv("HDW_MODEL_CONFIG_PATH", "/data/model-config/config.json")
    )
    maintenance_socket = Path(
        os.getenv(
            "HDW_MAINTENANCE_SOCKET",
            "/run/hdw-maintenance/maintenance.sock",
        )
    )
    maintenance_runtime_path = Path(
        os.getenv(
            "HDW_MAINTENANCE_RUNTIME_PATH",
            "/run/hdw-maintenance/llm-runtime.json",
        )
    )
    frp_public_host = os.getenv("HDW_FRP_PUBLIC_HOST", "").strip()
    internal_api_key = os.getenv("HDW_INTERNAL_API_KEY", "local-dev-key")
    enable_auth = os.getenv("HDW_ENABLE_AUTH", "false").lower() == "true"
    # 服务间调用（HDW_API → /internal/qa/query）的密钥。**与上面那个刻意分开**：
    # `internal_api_key` 只被 `_check_auth` 用，而 `_check_auth` 在 enable_auth
    # 为 false 时是空操作（默认部署就是 false）。两者合一的话，对外 API 的
    # 密钥一旦泄露，持有者可以绕过 HDW_API 直连 qa-api——那条路没有留档，
    # 也拿不到调用方维度的吊销。默认空串 = 该接口不开放（fail-closed）。
    api_internal_key = os.getenv("HDW_API_INTERNAL_KEY", "").strip()
    chatdata_root = Path(os.getenv("HDW_CHATDATA_ROOT", "/data/chatdata"))
    auth_csv_path = Path(os.getenv("HDW_AUTH_CSV_PATH", "/app/auth.csv"))
    auth_secret = os.getenv("HDW_AUTH_SECRET", "change_me")

    @property
    def llm_base_url(self) -> str:
        return self.local_llm_base_url

    @property
    def llm_model(self) -> str:
        return self.local_llm_model


settings = Settings()
