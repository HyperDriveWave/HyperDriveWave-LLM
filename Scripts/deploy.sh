#!/usr/bin/env bash
# HyperDriveWave 一键部署。
#
# 用法：
#   bash Scripts/deploy.sh                        # 交互式，自动探测
#   bash Scripts/deploy.sh --network offline      # 离线：只报缺，不下载
#   bash Scripts/deploy.sh --network mirror --proxy http://10.0.0.1:7890
#   bash Scripts/deploy.sh --bind 10.0.0.5        # 指定 WebUI 绑定的网卡地址
#   bash Scripts/deploy.sh --skip-models          # 模型已备好，跳过检查与下载
#   bash Scripts/deploy.sh --prefer gitee         # 第三方依赖优先走 gitee（国内网络建议）
#   bash Scripts/deploy.sh --setup-mirrors        # 先配好 Docker/pip/npm/apt 国内镜像源
#   bash Scripts/deploy.sh --port webui=3000,qa=8080   # 指定端口，跳过交互（见 --ports）
#   bash Scripts/deploy.sh --dry-run              # 只报告会改什么，一个文件都不写
#   bash Scripts/deploy.sh --takeover             # 接管本机上指向别处的已有安装
#   bash Scripts/deploy.sh --sync-model-config    # 把 .env 的模型/地址同步进 config.json
#                                                 # （只改这 4 个字段，其余原样保留；不做别的步骤）
#
# 设计原则：
#   1. **路径一律相对**。代码本身已经自定位（脚本用 BASH_SOURCE 推根目录、
#      compose 用 ../ 相对挂载），所以部署脚本的工作是**删掉 .env 里的绝对路径覆盖**，
#      把控制权还给这些默认值——而不是写一批新的绝对路径进去。
#      这样项目在家目录里移动后重跑一次即可恢复，不会"换机器就坏、再移动又坏"。
#   2. 启动逻辑不重写，末尾 exec Scripts/start.sh。
#   3. 能降级的降级并明确报告，不能降级的立刻失败。

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HDW_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
export HDW_ROOT

# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/detect.sh
. "$SCRIPT_DIR/lib/detect.sh"
# shellcheck source=lib/models.sh
. "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/ports.sh
. "$SCRIPT_DIR/lib/ports.sh"

ENV_FILE="$HDW_ROOT/Configs/.env"
ENV_EXAMPLE="$HDW_ROOT/Configs/.env.example"
COMPOSE_FILE="$HDW_ROOT/Configs/docker-compose.yml"

NET_MODE=""
PROXY=""
BIND_IP=""
SKIP_MODELS=0
SKIP_VERIFY=0
WITH_FRP=0
DRY_RUN=0
PREFER_HOST=""
SETUP_MIRRORS=0
PORT_OVERRIDE=""
SHOW_PORTS=0
ONLINE_ONLY=0
TAKEOVER=0
SYNC_MODEL_CONFIG=0

usage() {
  # 取开头连续的注释块。**不用硬编码行号**——早先写的是 `sed -n "2,21p"`，
  # 往头部加一行说明，它就会截到 `set -euo pipefail` 那一行上去。
  awk 'NR > 1 { if (/^#/) { sub(/^# ?/, ""); print; next } exit }' "${BASH_SOURCE[0]}"
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --network)    NET_MODE="${2:-}"; shift 2 ;;
    --proxy)      PROXY="${2:-}"; shift 2 ;;
    --bind)       BIND_IP="${2:-}"; shift 2 ;;
    --skip-models) SKIP_MODELS=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    --with-frp)   WITH_FRP=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    --prefer)     PREFER_HOST="${2:-}"; shift 2 ;;
    --setup-mirrors) SETUP_MIRRORS=1; shift ;;
    --port)       PORT_OVERRIDE="${2:-}"; shift 2 ;;
    --ports)      SHOW_PORTS=1; shift ;;
    --takeover)   TAKEOVER=1; shift ;;
    --sync-model-config) SYNC_MODEL_CONFIG=1; shift ;;
    -h|--help)    usage ;;
    *) die "未知参数：$1（--help 看用法）" ;;
  esac
done

case "$NET_MODE" in
  ""|online|mirror|offline) ;;
  *) die "--network 只能是 online / mirror / offline，收到：$NET_MODE" ;;
esac

# ═══ 阶段 0：前置检查与探测 ═══════════════════════════════════

step "前置检查"

need_cmd docker "安装 Docker Engine"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2（docker-compose v1 不支持 profiles）"
need_cmd curl ""; need_cmd tar ""; need_cmd awk ""; need_cmd sed ""
need_cmd python3 "resource_coordinator 与模型配置读写都依赖它"

if ! systemctl --user show-environment >/dev/null 2>&1; then
  die "systemd 用户管理器不可用。llama 和资源协调器都是用户级服务，没有它无法启动。
     常见原因：在容器里跑、或没有登录会话。"
fi

[ -f "$COMPOSE_FILE" ] || die "找不到 $COMPOSE_FILE，项目结构不完整"

# 端口检查已挪到「阶段 1.5：端口」——那里会读 .env、能改、能自动建议替代端口。
# 原来这里的写法有两个问题：
#   1. 读的是**shell 进程的环境**（`${HDW_WEBUI_PORT:-3000}`），而 deploy.sh
#      根本没 source .env。所以用户在 .env 里改了端口，这里仍在查旧端口。
#   2. 只列了 4 个端口，TLS/Neo4j/MCP/Postgres/Redis 和宿主的 llama 都没查。

FREE_GB="$(disk_free_gb "$HDW_ROOT")"
info "项目根：$HDW_ROOT"
info "磁盘可用：${FREE_GB}G"

step "环境探测"

detect_gpu
GPU_SUMMARY="无 NVIDIA 卡"
if [ "$HDW_GPU_COUNT" -gt 0 ]; then
  GPU_SUMMARY="$HDW_GPU_COUNT 张，选中 #$HDW_GPU_BEST_INDEX $HDW_GPU_NAME（cap $HDW_GPU_CAP，空闲 ${HDW_GPU_FREE_MIB}MiB）"
fi
info "GPU：$GPU_SUMMARY"

# 后端选择：看架构能不能在目标卡上跑，而不是看目录存不存在。
#
# **找不到后端不是致命错误**：从 GitHub 克隆下来的项目本来就没有编译好的
# llama-server（源码和产物都不进版本库），这时应该现场编译而不是直接退出。
# 构建放在阶段 3.5（拉完第三方源码之后）。
LLAMA_DIR="$HDW_ROOT/HDW_Inference/llama"
BACKEND_REL="$(select_llama_backend_dir "$LLAMA_DIR" "$HDW_GPU_CAP" "$HDW_GPU_COUNT")"
NEED_LLAMA_BUILD=0

if [ -z "$BACKEND_REL" ]; then
  NEED_LLAMA_BUILD=1
  LLAMA_DEVICE="cpu"
  warn "没有找到可用的 llama-server 二进制"
  log "  这是从版本库克隆后的**正常状态**——源码和编译产物都不进库。"
  log "  部署到阶段 3.5 时会自动拉源码并编译（CUDA 约 10 分钟，CPU 约 3 分钟）。"
else
  LLAMA_DEVICE="cpu"
  case "$BACKEND_REL" in
    *build-cuda*) LLAMA_DEVICE="CUDA0" ;;
    *build*)      LLAMA_DEVICE="Vulkan0" ;;
  esac
  info "推理后端：$BACKEND_REL（device=$LLAMA_DEVICE）"
fi

# 后端选错是"跑起来才炸"的典型：CUDA kernel 不匹配时 /health 照样通过。
if [ -n "$BACKEND_REL" ]; then
case "$BACKEND_REL" in
  *build-cuda-multi*)
    : # 多架构，目标卡在任何支持的架构上都没问题
    ;;
  *build-cuda*)
    BACKEND_ARCHES="$(llama_backend_arches "$LLAMA_DIR/$BACKEND_REL")"
    if [ "$HDW_GPU_COUNT" -gt 0 ] && ! arch_covers_cap "$BACKEND_ARCHES" "$HDW_GPU_CAP"; then
      # 编译产物不覆盖本机架构 —— 这正是"从别处拷来的二进制在新卡上跑不了"的情形。
      # 不直接死，改为让阶段 3.5 重编。
      warn "现有 CUDA 产物只含 sm_${BACKEND_ARCHES:-未知}，不覆盖本机 ${HDW_GPU_CAP}。
     将在部署时重新编译。"
      NEED_LLAMA_BUILD=1
      BACKEND_REL=""
    fi
    ;;
  *)
    warn "回退到非 CUDA 后端（$BACKEND_REL）。它不需要 NVIDIA 卡，但代价明确：
     - MTP 失效，解码吞吐明显下降
     - 旧版 llama.cpp 可能不认当前模型架构，启动会直接失败——
       所以最后的推理冒烟测试必须通过
     要拿到 CUDA + MTP，装好显卡和 CUDA toolkit 后重跑 deploy.sh 即可。"
    ;;
esac
fi

# CUDA 二进制链接 /usr/local/cuda/.../libcudart.so.13，目标机只有驱动没有 toolkit 时会起不来
if [ "$LLAMA_DEVICE" = "CUDA0" ] && ! cuda_runtime_present; then
  warn "找不到 CUDA runtime（/usr/local/cuda/targets/x86_64-linux/lib）。
     如果二进制目录里没有随包携带 runtime 库，llama 会启动失败。"
fi

if [ -z "$BIND_IP" ]; then
  BIND_IP="$(detect_lan_ip)"
fi
info "WebUI 绑定地址：$BIND_IP"

# 网络模式：不指定就交互式问，非交互（无 tty）默认 online
if [ -z "$NET_MODE" ]; then
  if [ -t 0 ]; then
    log ""
    log "网络模式（决定模型怎么来）："
    log "  1) online  —— 直连魔搭 / Docker Hub（默认）"
    log "  2) mirror  —— 走代理或内网镜像源"
    log "  3) offline —— 不下载，只报告缺什么"
    printf '选择 [1]: '
    read -r _ans
    case "${_ans:-1}" in
      1|"") NET_MODE=online ;;
      2) NET_MODE=mirror ;;
      3) NET_MODE=offline ;;
      *) die "无效选择：$_ans" ;;
    esac
  else
    NET_MODE=online
  fi
fi
info "网络模式：$NET_MODE"

# 代理：mirror 模式下没有代理就只能靠已配好的 docker registry mirror
if [ "$NET_MODE" = "mirror" ]; then
  if [ -z "$PROXY" ] && [ -z "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
    MIRRORS="$(docker_registry_mirrors)"
    if [ "$MIRRORS" = "[]" ] || [ -z "$MIRRORS" ]; then
      warn "mirror 模式但既没有 --proxy 也没有配置 docker registry-mirrors。
       注意：**镜像构建期（docker build 里的 pip）不读宿主机的镜像源配置**，
       只能通过代理生效。没有代理时，模型下载走镜像源可以，
       但 hdw-* 镜像的构建会去连公网 PyPI。"
    else
      info "docker registry mirrors：$MIRRORS"
    fi
  fi
fi

if [ "$NET_MODE" = "offline" ]; then
  info "离线模式：跳过下载与镜像构建，只校验本地是否齐备"
fi

# ── 镜像源 ──
# 拉基础镜像走 Docker Hub、构建期 pip 走 PyPI，在国内网络下都很慢甚至连不上。
# 显式 --setup-mirrors 才动手改 /etc（要 sudo、还会重启 docker），
# 其余情况只提示，不擅自改系统的包管理配置。
if [ "$SETUP_MIRRORS" = "1" ]; then
  step "配置镜像源"
  bash "$SCRIPT_DIR/setup_mirrors.sh" || warn "镜像源配置未全部成功，继续部署"
elif [ "$NET_MODE" = "mirror" ]; then
  _m="$(docker_registry_mirrors)"
  if [ "$_m" = "[]" ] || [ -z "$_m" ]; then
    warn "选了 mirror 模式但 Docker 还没配 registry-mirrors。
     拉基础镜像会走 Docker Hub（国内通常很慢）。先跑一次：
       bash Scripts/setup_mirrors.sh
     它会读本机现有配置并让你确认后再写。"
  fi
fi

# 决策快照。后续阶段只读它，不重复探测。
# dry-run 下不写——它的契约是"一个文件都不改"。
PLAN_FILE="$(deploy_state_dir)/plan.env"
if [ "$DRY_RUN" != "1" ]; then
mkdir -p "$(deploy_state_dir)"
{
  echo "# 部署决策快照，由 deploy.sh 生成。改了要重跑 deploy.sh。"
  echo "HDW_DEPLOY_NET=$NET_MODE"
  echo "HDW_DEPLOY_GPU_COUNT=$HDW_GPU_COUNT"
  echo "HDW_DEPLOY_GPU_CAP=$HDW_GPU_CAP"
  echo "HDW_DEPLOY_GPU_NAME=$HDW_GPU_NAME"
  echo "HDW_DEPLOY_LLAMA_BACKEND=$BACKEND_REL"
  echo "HDW_DEPLOY_LLAMA_DEVICE=$LLAMA_DEVICE"
  echo "HDW_DEPLOY_LAN_IP=$BIND_IP"
  echo "HDW_DEPLOY_START_TS=$(date +%s)"
} > "$PLAN_FILE"
dim "  决策快照：$PLAN_FILE"
fi

# ═══ 阶段 1：目录 ═════════════════════════════════════════════

step "准备运行目录"

bash "$SCRIPT_DIR/prepare_dirs.sh"

# prepare_dirs.sh 没建这三个，但 compose 要挂载它们。
# 不补建的话 Docker 会自动建成 root:root，之后普通用户读写都要 sudo。
RUNTIME_ROOT="$HDW_ROOT/HDW_Runtime"
for d in ingest model-config frp; do
  mkdir -p "$RUNTIME_ROOT/$d"
done
info "已补建 ingest / model-config / frp（prepare_dirs.sh 漏掉了这三个）"

# ── dry-run 到此为止 ──
#
# **必须在任何写操作之前退出**。最初这个退出点放在「装 systemd 单元 +
# daemon-reload」之后，结果是从一个临时目录跑 --dry-run 时，把用户真实的
# ~/.config/systemd/user/ 下两个单元改写成了指向那个临时目录——
# 当前进程还在跑旧的，但**下次重启就会去跑已经不存在的路径**。
# dry-run 的契约是"只看不改"，那就必须一次写操作都不做。
if [ "$DRY_RUN" = "1" ]; then
  log ""
  step "dry-run 报告（以下都**没有实际执行**）"
  log "  项目根    ：$HDW_ROOT"
  log "  GPU       ：$GPU_SUMMARY"
  log "  网络模式  ：$NET_MODE"
  log "  推理后端  ：${BACKEND_REL:-（无，需要构建）}"
  log "  WebUI 绑定：$BIND_IP"
  log ""
  log "  端口现状："
  ports_table
  _c="$(ports_conflicts)"
  if [ -n "$_c" ]; then
    log ""
    log "  端口冲突："
    printf '%s\n' "$_c" | while IFS=$'\t' read -r _k _p _d; do
      _s="$(port_find_free "$((_p + 1000))")"
      printf '    %s %s（建议改用 %s）\n' "$_p" "$_d" "${_s:-无可用替代}"
    done
  fi
  log ""
  log "  接下来会做（去掉 --dry-run 才执行）："
  log "    · 渲染 Configs/.env 与 HDW_Runtime/model-config/config.json"
  log "    · 安装 systemd 用户单元并 daemon-reload"
  [ "$NEED_LLAMA_BUILD" = "1" ] && log "    · 拉 llama.cpp 源码并编译（CUDA 约 10 分钟）"
  log "    · 下载缺失的模型与第三方依赖"
  log "    · 构建镜像、调 start.sh 启动、跑验收"
  log ""
  log "  **本次没有写入任何文件，也没有动 systemd。**"
  log ""
  log "  想看 .env 具体会改成什么：先直接跑一次（会自动备份成 .env.bak-<时间戳>），"
  log "  再 diff 那个备份。"
  exit 0
fi

# ── model-config/config.json：它和 .env 谁说了算 ──
#
# 这是「同一个值散在多处」里最容易踩的一个：qa-api 的 `_effective_profile`
# 让它**优先于 .env**（.env 只是 fallback），所以改 .env 的模型名或 base_url
# **不会生效，而且没有任何提示**——容器 /health 全绿、模型页正常，
# 只有提问时才看出不对。
#
# 约定（2026-09-18 定）：
#   · 生成时取 .env 的值——首次部署写出来的就该是 .env 说的那样
#   · 之后 **config.json 权威**，WebUI 里改的模型重启后要保留
#   · 想让 .env 重新生效，跑 `bash Scripts/deploy.sh --sync-model-config`
CONFIG_JSON="$RUNTIME_ROOT/model-config/config.json"

# 把 .env 的 4 个键写进 config.json，stdout 输出改动（制表符分隔的三列）。
#   create —— 文件不存在：写完整默认值
#   sync   —— 文件存在：**只更新那 4 个字段**，其余原样保留。
#             mtp_enabled / mmproj / permissions / retrieval / vision_priority
#             都是 UI 管的运行态设置，整份覆盖会把它们抹掉，比不改更糟。
write_model_config() {
  local mode="$1" _lb _lm _ob _om _tmp _changes
  _lb="$(env_get "$ENV_FILE" HDW_LOCAL_LLM_BASE_URL || echo '')"
  _lm="$(env_get "$ENV_FILE" HDW_LOCAL_LLM_MODEL || echo '')"
  _ob="$(env_get "$ENV_FILE" HDW_ONLINE_LLM_BASE_URL || echo '')"
  _om="$(env_get "$ENV_FILE" HDW_ONLINE_LLM_MODEL || echo '')"
  # 兜底值只在 .env 里连键都没有时才用得上
  _lb="${_lb:-http://host.docker.internal:1919/v1}"
  _lm="${_lm:-Qwen3.8-27B-GSQ-RCO-IQ3_S-mtp.gguf}"
  _ob="${_ob:-https://api.deepseek.com}"
  _om="${_om:-deepseek-flash}"

  # 先在临时文件里算好内容（读原文件不受属主影响），改动行走 stdout
  _tmp="$(mktemp)"
  _changes="$(python3 - "$CONFIG_JSON" "$mode" "$_lb" "$_lm" "$_ob" "$_om" "$_tmp" <<'PY'
import json, sys
from pathlib import Path

target, mode = Path(sys.argv[1]), sys.argv[2]
local_base, local_model, online_base, online_model = sys.argv[3:7]
out = Path(sys.argv[7])

FIELDS = (
    ("local", "base_url", local_base),
    ("local", "model", local_model),
    ("online", "base_url", online_base),
    ("online", "model", online_model),
)

if mode == "sync" and target.is_file():
    cfg = json.loads(target.read_text(encoding="utf-8"))
else:
    # create：完整默认值，只在本文件不存在时走到
    cfg = {
        "version": 2,
        "local": {
            "base_url": local_base,
            "model": local_model,
            "engine": "llama.cpp",
            "context_window": 262144,
            "multimodal_enabled": False,
            "mtp_enabled": True,
            "thinking_enabled": True,
            "model_options": [],
            "engine_options": ["llama.cpp", "FreeToken"],
        },
        "online": {
            "base_url": online_base,
            "model": online_model,
            "context_window": 262144,
            "multimodal_enabled": False,
            "thinking_enabled": True,
            "enabled_for_users": True,
            "model_options": [],
        },
        "retrieval": {"embedding_model": "bge-m3", "reranker_model": "bge-reranker-v2-m3"},
        "vision_priority": [],
    }

for section, key, value in FIELDS:
    current = (cfg.get(section) or {}).get(key)
    if current != value:
        print(f"{section}.{key}\t{current}\t{value}")
        cfg.setdefault(section, {})[key] = value

out.write_text(json.dumps(cfg, ensure_ascii=False, indent=4) + "\n", encoding="utf-8")
PY
)"

  # 搬到目标位置。**属主是个坑**：config.json 通常归 root——qa-api 容器以
  # root 身份写它（UI 里保存一次就会这样），于是宿主机用户直写会
  # Permission denied。首次部署刚生成时归当前用户，所以不能假定它一直可写。
  if cp "$_tmp" "$CONFIG_JSON" 2>/dev/null; then
    rm -f "$_tmp"; printf '%s' "$_changes"; return 0
  fi
  # 借容器搬。用与造成这个属主相同的机制，不需要 sudo。
  if docker run --rm -v "$(dirname "$CONFIG_JSON"):/d" -v "$_tmp:/src:ro" alpine \
       sh -c 'cat /src > "/d/$1"' _ "$(basename "$CONFIG_JSON")" 2>/dev/null; then
    rm -f "$_tmp"; printf '%s' "$_changes"; return 0
  fi
  rm -f "$_tmp"
  return 1
}

if [ "$SYNC_MODEL_CONFIG" = "1" ]; then
  step "按 .env 同步 model-config"
  _mc_fail_hint="config.json 写不进去。它通常归 root（qa-api 容器写入后即是），
       宿主机用户改不了。可手动执行（会覆盖这一份配置）：
         docker run --rm -v \"$(dirname "$CONFIG_JSON"):/d\" -v <新内容文件>:/src:ro \\
           alpine sh -c 'cat /src > /d/config.json'"
  if [ ! -f "$CONFIG_JSON" ]; then
    info "config.json 不存在——按 .env 生成一份（其余字段用默认值）"
    if write_model_config create >/dev/null; then
      ok "已生成 $CONFIG_JSON"
    else
      die "$_mc_fail_hint"
    fi
  else
    if ! _changes="$(write_model_config sync)"; then
      die "$_mc_fail_hint"
    fi
    if [ -z "$_changes" ]; then
      ok "config.json 与 .env 已经一致，无需改动"
    else
      printf '%s\n' "$_changes" | while IFS=$'\t' read -r _k _old _new; do
        info "  $_k：$_old → $_new"
      done
      ok "已按 .env 更新 $CONFIG_JSON"
    fi
  fi
  dim "  只改这四个字段；mtp / mmproj / 权限 / 检索模型等其他设置原样保留"
  dim "  注意：config.json 优先于 .env。下次改完 .env 要再跑一次本命令才生效。"
  exit 0
fi

# ═══ 阶段 1.5：端口 ═══════════════════════════════════════════
# 放在配置渲染之前——它要写 .env。

step "端口"

# 提前把 .env 建出来（阶段 2 也要用），否则端口读不到已有配置
if [ ! -f "$ENV_FILE" ]; then
  if [ ! -f "$ENV_EXAMPLE" ]; then
    die "既没有 $ENV_FILE 也没有 $ENV_EXAMPLE。
     正常情况下 .env.example 是随版本库一起来的，不该两个都缺。
     最可能的原因是**克隆不完整**——检查一下：
       git ls-files Configs/ | grep env
     如果只有 .env 而没有 .env.example，那是 .gitignore 的排除规则写得太宽
     （比如用了 \`Configs/.env.*\` 这种会把 .env.example 一起吞掉的模式），
     要去版本库里把 Configs/.env.example 补回来。"
  fi
  cp "$ENV_EXAMPLE" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  info "已从 .env.example 生成 Configs/.env"
fi
export HDW_ENV_FILE="$ENV_FILE"
export HDW_ROOT

if [ "$SHOW_PORTS" = "1" ]; then
  ports_table
  log ""
  c="$(ports_conflicts)"
  if [ -z "$c" ]; then
    info "没有检测到外部端口冲突"
  else
    log "检测到以下端口被外部占用："
    printf '%s\n' "$c" | while IFS=$'\t' read -r k p d; do
      printf '  %-6s %s  %s\n' "$p" "$d" "$(port_change_note "$k")"
    done
  fi
  log ""
  log "改端口：bash Scripts/deploy.sh --port webui=13000,qa=18080"
  exit 0
fi

# ── ① 命令行显式指定优先 ──
if [ -n "$PORT_OVERRIDE" ]; then
  info "按 --port 指定端口"
  IFS=',' read -r -a _pairs <<< "$PORT_OVERRIDE"
  for _pair in "${_pairs[@]}"; do
    _k="${_pair%%=*}"; _v="${_pair#*=}"
    [ "$_k" != "$_v" ] || die "端口写法应为 键=值，收到：$_pair"
    _key="$(port_key_of "$_k")" || die "未知端口键：$_k（用 --ports 看全部可选项）"
    if [ "$(port_changeable "$_key")" != "yes" ]; then
      die "$_key 不可更改：$(port_change_note "$_key")"
    fi
    port_apply "$_key" "$_v" || die "设置 $_key 失败"
  done
fi

# ── ② 冲突检测 + 自动建议 ──
CONFLICTS="$(ports_conflicts)"
if [ -n "$CONFLICTS" ]; then
  log ""
  warn "检测到端口冲突（占用者不是本项目）："
  while IFS=$'\t' read -r _k _p _d; do
    _sug="$(port_find_free "$((_p + 1000))")"
    printf '  %s %-6s %s\n' "⚠" "$_p" "$_d"
    if [ -n "$_sug" ]; then
      printf '      建议改用 %s\n' "$_sug"
      if confirm "      把 $_k 改成 $_sug ？"; then
        port_apply "$_k" "$_sug"
      else
        ALT="$(ask_value "      或手工指定 $_k 的端口" "$_p")"
        [ "$ALT" != "$_p" ] && port_apply "$_k" "$ALT"
      fi
    else
      warn "      往上试了 200 个端口都被占，请手工处理"
    fi
  done <<< "$CONFLICTS"
fi

# ── ③ 交互式逐项确认 ──
if [ "$DRY_RUN" != "1" ] && [ -t 0 ] && [ -z "$PORT_OVERRIDE" ]; then
  log ""
  log "当前端口："
  ports_table
  log ""
  if ! confirm "用以上端口？（选 n 则逐项修改）"; then
    log ""
    log "逐项填写（直接回车 = 保持当前值，填 - = 跳过）"
    while IFS=$'\t' read -r _k _var _def _desc _scope _ch; do
      [ -n "$_k" ] || continue
      if [ "$_ch" != "yes" ]; then
        dim "  $_desc（$_k）：不可更改 —— $(port_change_note "$_k")"
        continue
      fi
      _cur="$(port_get "$_k")"
      _new="$(ask_value "$_desc" "$_cur")"
      [ "$_new" = "-" ] && continue
      [ "$_new" = "$_cur" ] && continue
      if port_busy "$_new" && ! port_held_by_hdw "$_new"; then
        warn "    端口 $_new 已被占用"
        if ! confirm "    仍要用它？"; then continue; fi
      fi
      port_apply "$_k" "$_new"
    done < <(ports_manifest)
  fi
fi

# 记录进决策快照，方便排查"当时用的什么端口"
{
  echo "HDW_DEPLOY_PORT_WEBUI=$(port_get webui)"
  echo "HDW_DEPLOY_PORT_QA=$(port_get qa)"
  echo "HDW_DEPLOY_PORT_LLAMA=$(port_get llama)"
} >> "$PLAN_FILE"

# ═══ 阶段 1.6：推理后端（无 GPU 时引导切在线 API）══════════════
#
# 纯 CPU 跑 27B 模型约 1 token/s——回答一个问题要等几分钟，实际不可用。
# 与其装一个跑不动的系统让用户自己发现，不如在这里把在线 API 配好。
# 默认值取自 .env，用户可以直接回车沿用。

if [ "$HDW_GPU_COUNT" -eq 0 ]; then
  step "推理方式（未检测到 GPU）"

  log ""
  log "  没有可用的 NVIDIA 显卡（nvidia-smi 不存在或没有设备）。这影响两件事："
  log ""
  log "    · 本地推理：llama.cpp 只能走 CPU，27B 模型约 1 token/s，"
  log "      问一个问题要等好几分钟，实际不可用。"
  log "    · 知识入库的 GPU 加速：入库时本要临时抢占显卡跑嵌入与重排，"
  log "      无卡时这条路径不可用（入库会慢很多，但不影响已有知识库的问答）。"
  log ""
  log "  建议改用在线 API：问答立刻可用。代价是每次提问都走外网，"
  log "  且提问内容和检索到的文档片段会发给模型提供方。"
  log ""

  _cur_base="$(env_get "$ENV_FILE" HDW_ONLINE_LLM_BASE_URL || echo '')"
  _cur_model="$(env_get "$ENV_FILE" HDW_ONLINE_LLM_MODEL || echo '')"
  _cur_key="$(env_get "$ENV_FILE" HDW_ONLINE_LLM_API_KEY || echo '')"
  _cur_base="${_cur_base:-https://api.deepseek.com}"
  _cur_model="${_cur_model:-deepseek-flash}"

  if [ -n "$_cur_key" ]; then
    info "当前已配置在线 API（key 已填，不显示）"
  else
    info "在线 API 还没配 key"
  fi

  if confirm "切换到在线 API？"; then
    log ""
    log "填写在线模型配置（回车保持当前值；key 直接粘贴，不会回显到日志）"
    _new_base="$(ask_value "base_url" "$_cur_base")"
    _new_model="$(ask_value "model" "$_cur_model")"
    if [ -n "$_cur_key" ]; then
      printf '  api_key [已配置，回车保持不变]: ' >&2
      read -r _new_key
      _new_key="${_new_key:-$_cur_key}"
    else
      printf '  api_key（必填，否则提问会返回 503）: ' >&2
      read -r _new_key
    fi

    env_set "$ENV_FILE" HDW_ONLINE_LLM_BASE_URL "$_new_base"
    env_set "$ENV_FILE" HDW_ONLINE_LLM_MODEL "$_new_model"
    [ -n "$_new_key" ] && env_set "$ENV_FILE" HDW_ONLINE_LLM_API_KEY "$_new_key"
    # 默认推理模式设成 online。注意这只影响部分入口，
    # 每次问答真正取的是 auth.csv 里该用户的 default_inference_mode（见下）。
    env_set "$ENV_FILE" HDW_LLM_MODE "online"
    # 明确不启动本地 llama。不设这个的话 start.sh 仍会按 base_url 去拉 llama，
    # 然后在 CPU 上花几分钟加载 12G 模型，最后大概率 OOM 或超时。
    env_set "$ENV_FILE" HDW_SKIP_LOCAL_LLM "true"

    ok "在线 API 已配置：$_new_base / $_new_model"
    [ -n "$_new_key" ] || warn "没填 api_key，提问会返回 503（online LLM API key is not configured）"

    # ── 同步进 config.json ──
    # **不补这一步，前面全白做**：qa-api 的 `_effective_profile` 读的是
    # config.json 的 online.model / online.base_url，.env 只是 fallback。
    # 而 config.json 从首次部署起就一直存在，所以只写 .env 的话，
    # 用户在提示里输入的模型根本不会生效——却会看到上面那句成功提示。
    if ! _mc_changes="$(write_model_config sync)"; then
      warn "config.json 写不进去，在线模型切换**不会生效**（qa-api 读的是它）。
       它通常归 root（qa-api 容器写入后即是）。等部署跑完再执行：
         sudo chown \"\$USER\" HDW_Runtime/model-config/config.json
         bash Scripts/deploy.sh --sync-model-config"
    elif [ -n "$_mc_changes" ]; then
      printf '%s\n' "$_mc_changes" | while IFS=$'\t' read -r _k _old _new; do
        info "  同步 $_k：$_old → $_new"
      done
    fi

    # ── auth.csv 的默认推理模式 ──
    # **这一处不改，前面全白做**：每次问答的默认模式取的是
    # auth_store 里该用户的 default_inference_mode 字段
    # （app/main.py:2222 → _user_default_inference_mode），
    # 而不是 .env 的 HDW_LLM_MODE。本项目 98 个用户该字段都是 offline，
    # 所以不翻的话，用户提问仍然走离线 → 没本地模型 → 直接失败。
    _auth_csv="$HDW_ROOT/HDW_Security/auth/auth.csv"
    if [ -f "$_auth_csv" ]; then
      _offline_n="$(python3 -c "
import csv,sys
with open(sys.argv[1], encoding='utf-8-sig', newline='') as fh:
    print(sum(1 for r in csv.DictReader(fh) if (r.get('default_inference_mode') or '').strip().lower() != 'online'))
" "$_auth_csv" 2>/dev/null || echo 0)"
      if [ "${_offline_n:-0}" -gt 0 ]; then
        log ""
        log "  还有 $_offline_n 个用户的默认推理模式是「离线」。"
        log "  不改成「在线」的话，他们提问仍会走离线、直接失败——"
        log "  因为默认模式取自 auth.csv，不是 .env。"
        if confirm "  把这 $_offline_n 个用户的默认模式改为 online？"; then
          backup_once "$_auth_csv"
          python3 - "$_auth_csv" <<'PY'
import csv, sys
path = sys.argv[1]
with open(path, encoding="utf-8-sig", newline="") as fh:
    rows = list(csv.DictReader(fh))
    fields = list(rows[0].keys())
for r in rows:
    r["default_inference_mode"] = "online"
with open(path, "w", encoding="utf-8-sig", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=fields)
    w.writeheader()
    w.writerows(rows)
PY
          ok "  已把 $_offline_n 个用户改为 online（原文件已备份）"
        else
          warn "  保持 offline。这些用户需要在 WebUI 里手工切到「在线」才能提问。"
        fi
      fi
    fi

    log ""
    warn "本地推理（离线模式）已停用："
    log "    · 不会启动 llama 服务（HDW_SKIP_LOCAL_LLM=true）"
    log "    · WebUI 里仍能看到「离线」选项，但选中会失败——没有本地模型在跑"
    log "    · 部署结束后的推理冒烟测试会跳过（没有本地后端可测）"
    log ""
    log "  以后加了显卡，重跑 bash Scripts/deploy.sh 即可切回本地推理。"
    ONLINE_ONLY=1
  else
    warn "保持本地推理。请知悉：纯 CPU 下 27B 模型约 1 token/s，"
    warn "一次问答可能要等好几分钟，且知识入库的 GPU 加速不可用。"
  fi
fi

# ═══ 阶段 2：配置渲染 ═════════════════════════════════════════

step "渲染机器相关配置"

# 先确保 .env 存在
if [ ! -f "$ENV_FILE" ]; then
  [ -f "$ENV_EXAMPLE" ] || die "既没有 $ENV_FILE 也没有 $ENV_EXAMPLE"
  cp "$ENV_EXAMPLE" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  info "已从 .env.example 生成 Configs/.env"
fi
backup_once "$ENV_FILE"

# ── 关键：删掉绝对路径覆盖，把控制权还给代码里的相对默认值 ──
# 这几个键的默认值本来就是自定位的：
#   resource_coordinator.py  ROOT = Path(__file__).resolve().parents[1]
#   prepare_dirs.sh          ROOT = dirname($BASH_SOURCE)/..
#   docker-compose.yml       ${HDW_RUNTIME_ROOT:-../HDW_Runtime}（相对 compose 文件）
#   llama/start.sh           BINARY 自选 + SCRIPT_DIR
# 一旦 .env 用绝对路径覆盖，项目就不能移动了。删掉它们。
#
# 用注释掉而不是删除：保留可读性，万一有人需要显式覆盖可以从这里恢复。
unset_abs_path_key() {
  local key="$1" cur
  cur="$(env_get "$ENV_FILE" "$key" || true)"
  case "$cur" in
    /*)   # 绝对路径才处理；相对路径或空值已经是可移植的
      local tmp
      tmp="$(mktemp "$ENV_FILE.tmp.XXXXXX")"
      awk -v k="$key" '
        $0 ~ "^" k "=" { print "# [deploy] 已注释以保持可移植（代码默认值自定位）：" $0; next }
        { print }
      ' "$ENV_FILE" > "$tmp"
      chmod --reference="$ENV_FILE" "$tmp" 2>/dev/null || true
      mv -f "$tmp" "$ENV_FILE"
      dim "  已注释绝对路径覆盖：$key=$cur"
      ;;
  esac
}
for key in HDW_PROJECT_ROOT HDW_RUNTIME_ROOT HDW_LLAMA_BINARY HDW_ZVEC_COLLECTION_PATH \
           HDW_MODEL_CONFIG_PATH HDW_CHATDATA_ROOT; do
  unset_abs_path_key "$key"
done

# 真正需要按机器改的（不是路径，是环境）
env_set "$ENV_FILE" HDW_WEBUI_BIND "$BIND_IP"
env_set_if_empty "$ENV_FILE" HDW_COMPOSE_PROFILES "base knowledge web" || true

# 远端 RAG 默认清空：新机器上那个远端地址多半不存在，
# 留着会让每次问答有一半请求吃 3 秒连接超时。
if [ -z "$(env_get "$ENV_FILE" HDW_RAG_REMOTE_URLS || true)" ]; then
  env_set "$ENV_FILE" HDW_RAG_REMOTE_URLS ""
fi

# 交叉编码器重排开关由 RAG 设备推导：CPU 上 50 条候选要 10~14 秒
# （同一次检索里 embed ~0.1s、zvec ~0.04s，重排是唯一的大头）——远端 RAG 不可用
# 退回本机 CPU 时，本地知识库就成了整条问答链路的瓶颈。
# 所以 CPU 部署关掉（按混合检索的 RRF 融合分排序，单次 ~68ms）；GPU 部署保持开
# （重排 50 条 ~0.8s）。
# **用 env_set 而不是 env_set_if_empty**：.env.example 里有这个键（默认 false），
# 新机器从它复制出的 .env 非空——if_empty 会永远不生效，切换设备后也会留旧值。
_rag_device="$(env_get "$ENV_FILE" HDW_RAG_DEVICE || true)"
case "${_rag_device:-cpu}" in
  cpu) env_set "$ENV_FILE" HDW_RAG_RERANK "false" ;;
  *)   env_set "$ENV_FILE" HDW_RAG_RERANK "true"  ;;
esac

info ".env 已更新（HDW_WEBUI_BIND=$BIND_IP，绝对路径覆盖已清除）"

# ── model-config/config.json ──
# 隐藏硬依赖：llama/start.sh、resource_coordinator、qa-api 三方都读它，
# 但仓库里没有任何地方生成它。
if [ ! -f "$CONFIG_JSON" ]; then
  # 字段来源统一在 write_model_config 里（见阶段 1 之后的定义）：
  # 4 个字段都从 .env 取，不再是写死的字面量。
  write_model_config create >/dev/null \
    || die "写不出 $CONFIG_JSON。qa-api、llama/start.sh、resource_coordinator 三方都读它，没有它部署不可用。"
  # 归属当前用户：qa-api 要写回它，root 属主会让 PATCH /model-config 失败
  info "已生成 model-config/config.json（此前是隐藏硬依赖，仓库里没有）"
else
  dim "  model-config/config.json 已存在，保留（含 UI 里改过的模型选择）"
  dim "    要让 .env 的模型/地址生效：bash Scripts/deploy.sh --sync-model-config"
fi

# ── systemd 单元 ──
# 装到 ~/.config/systemd/user/ 而**不写回仓库**：
# 仓库里的单元保持原样，拷包不会带上一台机器的路径。
# 用 cp 而不是 start.sh 的 `systemctl --user link`——link 之后无法 disable。
UNIT_DIR="$(user_unit_dir)"
mkdir -p "$UNIT_DIR"

install_unit() {
  local name="$1" content="$2"
  local target="$UNIT_DIR/$name"
  if write_if_different "$target" "$content"; then
    UNIT_CHANGED=1
    info "已更新单元：$name"
  else
    dim "  单元未变：$name"
  fi
}

SD_ROOT="$(systemd_path "$HDW_ROOT")"
case "$SD_ROOT" in
  %h/*) dim "  项目在家目录下，单元用 %h/ 相对形式（家目录内移动无需重装）" ;;
  *)    warn "项目不在 \$HOME 下，单元只能写绝对路径；移动后需要重跑 deploy.sh" ;;
esac

UNIT_CHANGED=0

# ── 接管检查 ──
# 单元装在 ~/.config/systemd/user/，是**机器级**的：不检查的话，从 A 目录跑一次
# deploy.sh 就会把已在跑的 B 目录安装顶掉——当前进程还在跑旧的，
# 但下次重启会去跑新路径。踩过这个坑（从临时目录跑 --dry-run 时把真实安装改了）。
for _u in hyperdrivewave-llama.service hyperdrivewave-resource-coordinator.service; do
  _cur="$UNIT_DIR/$_u"
  [ -f "$_cur" ] || continue
  _old_root="$(sed -n 's/^WorkingDirectory=//p' "$_cur" 2>/dev/null | head -1)"
  # %h 形式要和当前 SD_ROOT 一致才算"同一个安装"
  if [ -n "$_old_root" ] && [ "$_old_root" != "$SD_ROOT" ]; then
    warn "已有安装指向别的目录："
    log "    $_u"
    log "      现有：$_old_root"
    log "      本次：$SD_ROOT"
    log "  继续会把它改指到本次的目录。正在运行的服务当前仍用旧路径，"
    log "  但下次重启就会切过来。"
    # 这是**破坏性**操作，非交互环境不能靠 confirm 的默认值自动通过——
    # 否则在 CI 或脚本里跑一次就会静默接管另一份安装。
    if [ ! -t 0 ] && [ "$TAKEOVER" != "1" ]; then
      die "检测到已有安装指向别处，且当前是非交互环境。
     确认要接管的话加 --takeover 显式声明：
       bash Scripts/deploy.sh --takeover
     或者换一台机器部署。"
    fi
    if ! confirm "  确认接管？"; then
      die "已取消。要部署到别处请换一台机器，或先手工停掉旧安装：
       systemctl --user disable --now hyperdrivewave-llama.service hyperdrivewave-resource-coordinator.service"
    fi
  fi
done

install_unit "hyperdrivewave-llama.service" "[Unit]
Description=HyperDriveWave llama.cpp local inference
After=default.target

[Service]
Type=simple
WorkingDirectory=$SD_ROOT
EnvironmentFile=-$SD_ROOT/Configs/.env
ExecStart=$SD_ROOT/HDW_Inference/llama/start.sh
Restart=always
RestartSec=3
TimeoutStopSec=60
KillSignal=SIGINT

[Install]
WantedBy=default.target
"

install_unit "hyperdrivewave-resource-coordinator.service" "[Unit]
Description=HyperDriveWave GPU resource coordinator
After=default.target

[Service]
Type=simple
WorkingDirectory=$SD_ROOT
EnvironmentFile=-$SD_ROOT/Configs/.env
Environment=HDW_PROJECT_ROOT=$SD_ROOT
Environment=HDW_MODEL_CONFIG_PATH=$SD_ROOT/HDW_Runtime/model-config/config.json
Environment=HDW_MAINTENANCE_SOCKET=$SD_ROOT/HDW_Runtime/maintenance/maintenance.sock
ExecStart=/usr/bin/python3 $SD_ROOT/Scripts/resource_coordinator.py
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
"

# frpc 只在需要外网访问时装。装了也不 enable——启停由控制中心的
# 「外网访问」页控制（走 coordinator 的 /frp-enable），这里抢先 enable 会打架。
if [ "$WITH_FRP" = "1" ]; then
  install_unit "hyperdrivewave-frpc.service" "[Unit]
Description=HyperDriveWave public FRP client
After=default.target

[Service]
Type=simple
WorkingDirectory=$SD_ROOT
ExecStart=$SD_ROOT/HDW_Frontend/FRP/bin/frpc -c $SD_ROOT/HDW_Frontend/FRP/conf/frpc_hdw_public.toml
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
"
else
  dim "  跳过 frpc 单元（默认不部署外网访问，需要时加 --with-frp）"
fi

systemctl --user daemon-reload


# ═══ 阶段 3：第三方依赖 ═══════════════════════════════════════
# 排在模型之前：镜像构建依赖源码（hdw-mineru 的 build.context 就是 MinerU 仓库），
# 源码不到位的话后面 build 一定失败。

step "第三方依赖"
bash "$SCRIPT_DIR/fetch_vendors.sh" --network "$NET_MODE" ${PREFER_HOST:+--prefer "$PREFER_HOST"} || {
  warn "第三方依赖未全部就绪。缺 MinerU 会导致 hdw-mineru 镜像构建失败；
     缺 aora-bot 会导致 WebUI 的情绪球加载不出来。"
}

# ═══ 阶段 3.5：构建 llama.cpp ═════════════════════════════════
# 排在拉源码之后、建镜像之前。从 GitHub 克隆的项目里没有编译好的
# llama-server，必须在这里补上，否则后面 start.sh 会起不来本地推理。

if [ "$NEED_LLAMA_BUILD" = "1" ]; then
  step "构建 llama.cpp"

  if [ "$DRY_RUN" = "1" ]; then
    info "--dry-run：跳过实际编译（这一步要 3-40 分钟）"
  elif [ "$NET_MODE" = "offline" ]; then
    warn "离线模式下无法拉取 llama.cpp 源码（它不在离线包里时会失败）。
     如果用的是 pack_hdw.sh 打出来的包，源码和编译产物应该都在，
     不该走到这里——请检查包是否完整。"
  else
    bash "$SCRIPT_DIR/build_llama.sh" || die "llama.cpp 构建失败。
     没有本地推理后端的话，本地问答与知识入库都无法工作。
     可以只部署在线模式：重跑并选择「切换到在线 API」。"
  fi

  # 重新选一次后端——刚编出来的产物现在应该在
  BACKEND_REL="$(select_llama_backend_dir "$LLAMA_DIR" "$HDW_GPU_CAP" "$HDW_GPU_COUNT")"
  if [ -n "$BACKEND_REL" ]; then
    case "$BACKEND_REL" in
      *build-cuda*) LLAMA_DEVICE="CUDA0" ;;
      *build*)      LLAMA_DEVICE="Vulkan0" ;;
    esac
    ok "推理后端：$BACKEND_REL（device=$LLAMA_DEVICE）"
    NEED_LLAMA_BUILD=0
  elif [ "$DRY_RUN" != "1" ]; then
    warn "构建后仍找不到可用的 llama-server。本地推理将不可用。"
  fi
fi

# ═══ 阶段 4：模型 ═════════════════════════════════════════════

if [ "$SKIP_MODELS" = "1" ]; then
  step "模型检查（已跳过）"
else
  step "检查模型权重"
  bash "$SCRIPT_DIR/fetch_models.sh" --network "$NET_MODE" ${PROXY:+--proxy "$PROXY"}
fi

# ═══ 阶段 5：镜像 ═════════════════════════════════════════════
# 顺序有讲究：hdw-mineru 的 Dockerfile 第一行是 FROM hyperdrivewave-hdw-rag:latest，
# 但 compose 里 mineru 没声明对 rag 的 depends_on，`up --build` 的构建顺序无保证。

if [ "$NET_MODE" = "offline" ]; then
  step "准备镜像（离线）"
  bash "$SCRIPT_DIR/deploy_images_offline.sh" 2>/dev/null || \
    warn "离线镜像准备脚本不可用；请确保所需镜像已 docker load 过"
else
  step "构建镜像"
  info "先单独构建 hdw-rag（hdw-mineru 的 FROM 依赖它，无法靠 compose 排序保证）"
  ( cd "$HDW_ROOT/Configs" && \
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" build ${PROXY:+--build-arg "HTTPS_PROXY=$PROXY" --build-arg "HTTP_PROXY=$PROXY"} hdw-rag )
  ok "hdw-rag 镜像就绪"
fi

# ═══ 阶段 6：调用既有启动入口 ═══════════════════════════════
# 不在这里重写启动逻辑：项目的启动入口是 Scripts/start.sh（README §10.3 的契约），
# 它已经处理了 profile 解析、协调器先起、socket 等待、llama 健康轮询。
# 部署脚本重写一遍只会让两条路径逐渐分叉。

step "启动服务"
bash "$SCRIPT_DIR/start.sh"

# ═══ 阶段 7：验收 ═════════════════════════════════════════════

if [ "$SKIP_VERIFY" = "1" ]; then
  step "验收（已跳过）"
else
  step "验收"
  bash "$SCRIPT_DIR/deploy_verify.sh" || {
    log ""
    warn "验收未全部通过。上面标 [失败] 的项需要处理后再跑一次：bash Scripts/deploy_verify.sh"
  }
fi

# ═══ 摘要 ═════════════════════════════════════════════════════

log ""
log "════════════════ 部署摘要 ════════════════"
log "项目根    ：$HDW_ROOT"
log "推理后端  ：$BACKEND_REL（device=$LLAMA_DEVICE）"
log "GPU       ：$GPU_SUMMARY"
log "网络模式  ：$NET_MODE"
log "WebUI     ：http://$BIND_IP:${HDW_WEBUI_PORT:-3000}"
log ""

# 不开 linger 的话用户级服务只在登录会话存在时运行，重启后 llama/协调器不会自启。
# 这是「部署完看着好、重启就没了」的元凶，所以顺手做掉（需要 sudo 密码）。
if ! linger_enabled; then
  info "开启 linger（重启后用户级服务才能自启，需要 sudo）"
  if sudo loginctl enable-linger "$(whoami)"; then
    ok "linger 已开启"
  else
    warn "开启 linger 失败。手动执行：sudo loginctl enable-linger $(whoami)
     不开的话重启机器后 llama / 协调器不会自动起来，需要先登录一次。"
  fi
fi

log "不可用的能力（如有）："
if [ "${HDW_SKIP_LOCAL_LLM:-false}" = "true" ]; then
  # 无 GPU 且选了在线 API。这里必须说清楚，否则用户会在 WebUI 里
  # 点「离线」然后一直失败，还不知道为什么。
  log "  · 本地推理（离线模式）：已停用 —— 未启动 llama 服务"
  log "      前端仍能看到「离线」选项，但选中会失败。要恢复需要一张 NVIDIA 卡，"
  log "      然后重跑 bash Scripts/deploy.sh。"
  log "  · 知识入库的 GPU 加速：不可用（入库会慢很多，不影响已有知识库的问答）"
elif [ "$HDW_GPU_COUNT" -eq 0 ]; then
  log "  · 无 NVIDIA 卡：本地推理走 CPU，约 1 token/s，一次问答要等几分钟"
  log "  · 知识入库的 GPU 加速路径（/prepare）不可用"
fi
case "$BACKEND_REL" in
  *build-cuda*) : ;;
  *) log "  · 非 CUDA 后端：MTP 已失效，解码吞吐明显下降" ;;
esac
if [ "$WITH_FRP" != "1" ]; then
  log "  · 外网访问：未部署 frpc（需要时重跑 deploy.sh --with-frp）"
fi

log ""
log "下一步："
log "  1. 灌知识库（若之前没灌过）：bash Scripts/ingest_knowledge.sh <文档目录>"
log "  2. 接远端 RAG 节点（若有）：bash Scripts/deploy_remote_rag.sh --help"
log "  3. 日常巡检：bash Scripts/healthcheck.sh    完整验收：bash Scripts/deploy_verify.sh"
log ""
if [ "${HDW_WARNINGS:-0}" -gt 0 ]; then
  log "本次有 $HDW_WARNINGS 条警告，请回看上面的 [警告]。"
fi
ok "部署流程结束"
