#!/usr/bin/env bash
# 检查插件包：和安装时同一套解析和校验，再检查商店信息和图片，最后给出插件包里的文件和摘要
# （核心镜像里的 wonton-core plugin check）。不连 Docker 里的核心，也不联网。
#
#   scripts/check.sh              不合格时退出码 1；只有提醒时照常通过
#   scripts/check.sh --official   按官方索引的要求：镜像按摘要固定、长期运行的服务有健康检查、写了标签、许可证、作者和声明
# 清单是 kind: system 的插件是官方系统组件，自动按 --official 检查。官方要求里的镜像摘要要等发布流程推完镜像、写回
# compose 才有，PR 上还没有：本仓库 images/<名字>/ 构建的镜像先只提醒，发布时 publish.sh --official 照常卡。
# 一个仓库放多家插件时，WONTON_PLUGIN 指定插件目录（如 WONTON_PLUGIN=<名>）。
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

need docker python3
case "${1:-}" in
  '' | --official) ;;
  *) die "用法：scripts/check.sh [--official]" ;;
esac
need_core_command check
need_plugin
# 套件自己的命令（logs、diag）的用例：用假 docker，不碰真的 Docker。
"$root/scripts/dev_test.sh"

# 清单引用、且由本仓库 images/<名字>/ 构建的镜像仓库（发布时才推得上、写得回摘要）。
built_image_repos() {
  local -a names=()
  local dir
  for dir in "$plugin"/images/*/; do
    [[ -d "$dir" ]] && names+=("$(basename "$dir")")
  done
  ((${#names[@]})) || return 0
  python3 - "$plugin/docker-compose.yml" "${names[@]}" <<'PY'
import re, sys
path, *names = sys.argv[1:]
repos = set()
for line in open(path, encoding="utf-8"):
    match = re.match(r"^\s*image:\s*(?:&\S+\s+)?(\S+?)(?=[:@\s]|$)", line)
    if match and any(match[1].endswith("/" + name) for name in names):
        repos.add(match[1])
print("\n".join(sorted(repos)))
PY
}

# 核心只在清单 spec 太新时报错，并顺带说出支持到哪一版；插件 spec 旧于核心时静默通过，模板照抄旧 spec 也不吭声。
# 拿一个必报太新的最小清单去问核心支持到哪版（问不到就不提醒），比清单的 spec 旧就提醒一句。
spec_reminder() {
  local facts plugin_spec core_max probe core_out a1 a2 b1 b2
  facts="$(docker compose -f "$plugin/docker-compose.yml" config --no-interpolate --format json 2>/dev/null)" || return 0
  plugin_spec="$(python3 - "$facts" <<'PY'
import json, sys
try:
    print(json.loads(sys.argv[1]).get("x-wonton", {}).get("spec", ""))
except Exception:
    pass
PY
)" || return 0
  [[ "$plugin_spec" =~ ^[0-9]+\.[0-9]+$ ]] || return 0
  probe="$(mktemp -d)" || return 0
  printf 'x-wonton:\n  spec: "99.0"\n' >"$probe/docker-compose.yml"
  core_out="$(in_core "$probe" plugin check /plugin 2>&1 || true)"
  rm -rf "$probe"
  [[ "$core_out" =~ 只支持到[[:space:]]+([0-9]+\.[0-9]+) ]] || return 0
  core_max="${BASH_REMATCH[1]}"
  IFS=. read -r a1 a2 <<<"$plugin_spec"
  IFS=. read -r b1 b2 <<<"$core_max"
  if ((a1 > b1 || (a1 == b1 && a2 >= b2))); then
    return 0
  fi
  echo "提醒：清单是 spec $plugin_spec，核心镜像 $(core_image) 支持到 $core_max；新插件建议写现行版本（字段见 https://github.com/wontonapp/wonton-docs/blob/main/plugin-spec.md）。" >&2
}

check_args=("$@")
kind="$(plugin_kind)"
built=""
if [[ "$kind" == system ]]; then
  check_args+=(--official)
  built="$(built_image_repos)"
fi
output="$(mktemp)"
cleaned="$(mktemp)"
trap 'rm -f "$output" "$cleaned"' EXIT
set +e
in_core "$plugin" plugin check /plugin "${check_args[@]}" >"$output" 2>&1
status=$?
set -e
if ((status != 0)) && [[ -n "$built" ]]; then
  python3 - "$output" "$cleaned" "$built" <<'PY'
import re, sys
source, target, built = sys.argv[1], sys.argv[2], set(sys.argv[3].splitlines())
lines = open(source, encoding="utf-8").read().splitlines()
reminders = []
try:
    header = lines.index("不合格：")
except ValueError:
    header = None
if header is None:
    kept = lines
else:
    kept_after = []
    for line in lines[header + 1:]:
        match = re.match(r"\s*- service \S+ image (\S+) isn't pinned by digest", line)
        image = re.sub(r"@sha256:.*$", "", match[1]) if match else ""
        if image and re.sub(r":[^/]*$", "", image) in built:
            reminders.append(line.strip().removeprefix("- "))
        else:
            kept_after.append(line)
    problems = [line for line in kept_after if line.startswith("  - ")]
    kept = lines[:header] + (["不合格："] if problems else []) + kept_after
for line in reminders:
    print(f"提醒：{line}（发布时按摘要固定，publish.sh 会卡）", file=sys.stderr)
open(target, "w", encoding="utf-8").write("\n".join(kept) + ("\n" if kept else ""))
PY
  # 都只是本仓库构建的镜像没固定摘要时，不再算不合格。
  grep -qx '不合格：' "$cleaned" || status=0
  output="$cleaned"
fi
cat "$output"
# 清单的 spec 比测试用的核心新：错在核心太旧，不在插件，核心也不会往下逐项检查。单独给一句结论，CI 上再标成
# 注解，免得读的人以为插件写坏了。
if [[ "$(cat "$output")" =~ 插件按规范[[:space:]]+([0-9]+\.[0-9]+).*只支持到[[:space:]]+([0-9]+\.[0-9]+) ]]; then
  verdict="需要核心支持 spec ≥ ${BASH_REMATCH[1]}，测试用的核心 $(core_image) 只到 ${BASH_REMATCH[2]}：换新核心（WONTON_CORE_IMAGE，CI 手动触发时填 core-image），不是插件的问题。"
  echo "$verdict" >&2
  [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::error title=核心镜像太旧::$verdict"
  exit "$status"
fi
spec_reminder
exit "$status"
