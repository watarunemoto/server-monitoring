#!/usr/bin/env bash
set -euo pipefail

# 依存: jq
# sudo apt-get install -y jq

# 1) sensors をJSONで一度だけ取得
SENSORS_JSON="$(sensors -j 2>/dev/null || true)"

# 利用可能な coretemp デバイス一覧（例: coretemp-isa-0000, coretemp-isa-0001）
mapfile -t CORETEMP_KEYS < <(printf '%s' "$SENSORS_JSON" \
  | jq -r 'keys[] | select(test("^coretemp-isa-"))' | sort)

# ソケット番号 -> coretempデバイス名 を推定
socket_to_dev() {
  local sock="$1"
  local expected="coretemp-isa-$(printf "%04d" "$sock")"
  for k in "${CORETEMP_KEYS[@]}"; do
    [[ "$k" == "$expected" ]] && { printf '%s\n' "$k"; return; }
  done
  if [[ "$sock" -lt "${#CORETEMP_KEYS[@]}" ]]; then
    printf '%s\n' "${CORETEMP_KEYS[$sock]}"
  else
    printf '\n'
  fi
}

# デバイス配下の Package 温度
get_pkg_temp_by_dev() {
  local dev="$1"
  [[ -z "$dev" ]] && { printf 'N/A'; return; }
  local val
  val="$(printf '%s' "$SENSORS_JSON" | jq -r --arg d "$dev" '
    .[$d]? | to_entries[]
    | select(.key | test("^Package id [0-9]+$"))
    | .value | to_entries[] | select(.key|test("^temp[0-9]+_input$")) | .value
  ' | head -n1)"
  [[ -z "$val" ]] && val="N/A"
  printf '%s' "$val"
}

# デバイス配下の "Core <n>" キー一覧（<n>数値で昇順）を、空白区切りで返す
list_core_keys_sorted() {
  local dev="$1"
  printf '%s' "$SENSORS_JSON" | jq -r --arg d "$dev" '
    .[$d]? | keys[] | select(test("^Core [0-9]+$"))
    | capture("^Core (?<n>[0-9]+)$").n | tonumber
  ' | sort -n | awk '{printf (NR==1?$0:" "$0)}'
}

# デバイス＋"Core <n>" の温度
get_core_temp_by_dev_coreN() {
  local dev="$1" coreN="$2"
  [[ -z "$dev" || -z "$coreN" ]] && { printf 'N/A'; return; }
  local val
  val="$(printf '%s' "$SENSORS_JSON" | jq -r --arg d "$dev" --arg n "$coreN" '
    .[$d]? | .["Core " + $n]? // empty
    | to_entries[] | select(.key|test("^temp[0-9]+_input$")) | .value
  ' | head -n1)"
  [[ -z "$val" ]] && val="N/A"
  printf '%s' "$val"
}

# 各ソケットごとに "Core <n>" の番号リスト（昇順）を配列に持つ
declare -A CORE_LIST_STR
for sock in 0 1 2 3; do
  dev="$(socket_to_dev "$sock")"
  [[ -z "$dev" ]] && continue
  CORE_LIST_STR["$sock"]="$(list_core_keys_sorted "$dev")"
done

# 各ソケットの「今どのコア番目まで出力したか」カウンタ
declare -A CORE_IDX
CORE_IDX["0"]=0; CORE_IDX["1"]=0; CORE_IDX["2"]=0; CORE_IDX["3"]=0

# 2) lscpu -e をパース（ヘッダから列位置を自動検出）
LC_ALL=C lscpu -e | awk '
  NR==1 {
    for(i=1;i<=NF;i++){
      if($i=="CPU") cpu_col=i
      else if($i=="SOCKET") sock_col=i
      else if($i=="CORE") core_col=i
      else if($i ~ /^L1d:L1i:L2:L3/) caches_col=i
    }
    next
  }
  NR>1 {
    if(!(cpu_col && sock_col && core_col)) next
    print $cpu_col, $sock_col, $core_col
  }
' | sort -k2,2n -k3,3n -k1,1n | \
while read -r CPU SOCKET CORE; do
  # ソケットの見出し
  if [[ "${CUR_SOCKET:-}" != "$SOCKET" ]]; then
    CUR_SOCKET="$SOCKET"
    DEV="$(socket_to_dev "$SOCKET")"
    PKG_TEMP="$(get_pkg_temp_by_dev "$DEV")"
    echo "[Socket $SOCKET] Package Temp: ${PKG_TEMP}°C"
    CUR_CORE=""
    CORE_IDX["$SOCKET"]=0
  fi

  # コア見出し（インデックス対応）
  if [[ "${CUR_CORE:-}" != "$CORE" ]]; then
    CUR_CORE="$CORE"
    DEV="$(socket_to_dev "$SOCKET")"
    # このソケットの Core N リスト（空白区切り）
    CORE_LIST="${CORE_LIST_STR[$SOCKET]:-}"
    CORE_N="?"

    if [[ -n "$CORE_LIST" ]]; then
      # N番目（0始まり）の Core 番号を取り出す
      idx="${CORE_IDX[$SOCKET]}"
      # cut で idx+1 番目のフィールドを取得
      CORE_N="$(awk -v i=$((idx+1)) '{print $i}' <<<"$CORE_LIST" 2>/dev/null || true)"
      [[ -z "$CORE_N" ]] && CORE_N="?"
    fi

    CORE_TEMP="$(get_core_temp_by_dev_coreN "$DEV" "$CORE_N")"
    echo " ├─ Core $CORE (sensors: Core ${CORE_N}) Temp: ${CORE_TEMP}°C"
    # 次のコアへ
    CORE_IDX["$SOCKET"]=$(( ${CORE_IDX[$SOCKET]} + 1 ))
  fi

  # スレッド（論理CPU）
  echo " │    └─ Thread CPU $CPU"
done
