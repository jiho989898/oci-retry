#!/usr/bin/env bash
# OCI Always Free ARM(A1) 인스턴스: 점검/자동 구성/생성 시도 올인원 스크립트
#
#   bash oci_arm.sh check    # 내 계정에서 필요한 것이 있는지 확인, 없으면 만들지 물어봄
#   bash oci_arm.sh launch   # 필요한 것 확인/생성 후 인스턴스 생성 시도 (GitHub Actions용)
#
# 사용자가 줘야 하는 값은 인증 정보 6개뿐입니다. (아래 [설정])
# AD, 이미지, VCN, 인터넷 게이트웨이, 라우트, 서브넷은 스크립트가 알아서 찾거나 만듭니다.
# 주의: 값을 채운 파일은 GitHub에 올리지 마세요. (GitHub에서는 Secrets/환경변수로 전달)

MODE="${1:-check}"

############ [설정] 로컬 실행 시 아래 6개만 채우세요 ############
OCI_USER="${OCI_USER:-}"                 # ocid1.user.oc1..xxxx
OCI_TENANCY="${OCI_TENANCY:-}"           # ocid1.tenancy.oc1..xxxx
OCI_FINGERPRINT="${OCI_FINGERPRINT:-}"   # aa:bb:cc:...
OCI_KEY_FILE="${OCI_KEY_FILE:-$HOME/.oci/oci_api_key.pem}"        # 개인키(.pem) 경로
OCI_REGION="${OCI_REGION:-ap-singapore-1}"
OCI_SSH_PUBKEY_FILE="${OCI_SSH_PUBKEY_FILE:-$HOME/.ssh/oci_arm.pub}"  # SSH 공개키(.pub) 경로
##############################################################
# (GitHub Actions에서는 OCI_KEY_CONTENT, OCI_SSH_PUBKEY 환경변수로 내용을 직접 전달)

OCPUS="${OCPUS:-1}"; MEM_GB="${MEM_GB:-6}"; NAME="${INSTANCE_NAME:-arm-free}"
SHAPE="VM.Standard.A1.Flex"
set -u
PASS=0; FAIL=0
ok()   { echo "  [OK]   $1"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
info() { echo "  [INFO] $1"; }
sec()  { echo; echo "== $1 =="; }
val()  { local v; v=$("$@" 2>/dev/null); [ "$v" = "null" ] && v=""; echo "$v"; }
confirm() {
  [ "$MODE" = "launch" ] && return 0
  [ "${YES:-}" = "1" ] && return 0
  read -r -p "  → $1 [y/N] " a; [ "$a" = "y" ] || [ "$a" = "Y" ]
}
die() { echo; echo "중단: $1"; exit 1; }

# ---------- 0. 입력/도구 ----------
sec "0. 입력값과 도구"
for v in OCI_USER OCI_TENANCY OCI_FINGERPRINT OCI_REGION; do
  [ -n "${!v}" ] && ok "$v 입력됨" || bad "$v 를 채워주세요"
done
command -v oci >/dev/null 2>&1 && ok "oci CLI ($(oci --version 2>/dev/null))" || { bad "oci CLI 없음 → pip install oci-cli"; }

if [ -n "${OCI_KEY_CONTENT:-}" ]; then
  export OCI_CLI_KEY_CONTENT="$OCI_KEY_CONTENT"; ok "API 개인키(환경변수) 사용"
elif [ -f "$OCI_KEY_FILE" ] && head -1 "$OCI_KEY_FILE" | grep -q BEGIN; then
  export OCI_CLI_KEY_FILE="$OCI_KEY_FILE"; ok "API 개인키 파일 정상"
else bad "API 개인키를 찾을 수 없음: $OCI_KEY_FILE"; fi

if [ -n "${OCI_SSH_PUBKEY:-}" ]; then SSH_PUB=$(echo "$OCI_SSH_PUBKEY" | tr -d '\r\n')
elif [ -f "$OCI_SSH_PUBKEY_FILE" ]; then SSH_PUB=$(tr -d '\r\n' < "$OCI_SSH_PUBKEY_FILE")
else SSH_PUB=""; fi
if echo "$SSH_PUB" | grep -qE '^(ssh-(rsa|ed25519)|ecdsa-)'; then ok "SSH 공개키 정상"
else bad "SSH 공개키 없음/형식 오류 ($OCI_SSH_PUBKEY_FILE). 없으면: ssh-keygen -t ed25519 -f ~/.ssh/oci_arm -N \"\""; fi
[ "$FAIL" -gt 0 ] && die "위 항목을 먼저 해결하세요."

export OCI_CLI_USER="$OCI_USER" OCI_CLI_TENANCY="$OCI_TENANCY" \
       OCI_CLI_FINGERPRINT="$OCI_FINGERPRINT" OCI_CLI_REGION="$OCI_REGION" \
       OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
T="$OCI_TENANCY"   # 루트 컴파트먼트 사용

# ---------- 1. 인증 ----------
sec "1. 인증과 홈 리전"
OUT=$(oci iam region-subscription list 2>&1) || {
  bad "인증 실패 → user/tenancy/fingerprint/개인키/리전 확인"
  echo "$OUT" | grep -E '"code"|"message"' | head -3; die "인증되지 않으면 진행할 수 없습니다."; }
ok "인증 성공"
HOME_REGION=$(val oci iam region-subscription list --query 'data[?"is-home-region"==`true`]."region-name" | [0]' --raw-output)
if [ -n "$HOME_REGION" ]; then
  [ "$HOME_REGION" = "$OCI_REGION" ] && ok "홈 리전과 일치 ($OCI_REGION)" \
    || bad "홈 리전은 $HOME_REGION 인데 $OCI_REGION 을 지정함 (Always Free는 홈 리전만 가능)"
fi

# ---------- 2. 가용성 도메인 ----------
sec "2. 가용성 도메인(자동 탐색)"
ADS=()
while IFS= read -r line; do
  [ -n "$line" ] && ADS+=("$line")
done < <(oci iam availability-domain list --compartment-id "$T" --query 'data[].name' --raw-output 2>/dev/null | tr -d '[]," ' | grep .)
[ "${#ADS[@]}" -gt 0 ] && ok "AD ${#ADS[@]}개: ${ADS[*]}" || { bad "AD 조회 실패"; die "AD를 찾을 수 없습니다."; }

# ---------- 3. 이미지 ----------
sec "3. ARM용 Ubuntu 이미지(자동 탐색)"
IMAGE_ID=""
for ver in 24.04 22.04; do
  IMAGE_ID=$(val oci compute image list --compartment-id "$T" --operating-system "Canonical Ubuntu" \
    --operating-system-version "$ver" --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
    --query 'data[0].id' --raw-output)
  [ -n "$IMAGE_ID" ] && { ok "Ubuntu $ver aarch64 이미지 발견"; break; }
done
[ -n "$IMAGE_ID" ] || { bad "A1 호환 Ubuntu 이미지를 찾지 못함"; die "이미지 없음"; }

# ---------- 4. 네트워크 ----------
sec "4. 네트워크(퍼블릭 서브넷 + 인터넷 게이트웨이)"
SUBNET_ID=$(val oci network subnet list --compartment-id "$T" --lifecycle-state AVAILABLE \
  --query 'data[?"prohibit-public-ip-on-vnic"==`false`].id | [0]' --raw-output)
if [ -n "$SUBNET_ID" ]; then
  ok "기존 퍼블릭 서브넷 사용"
  RT=$(val oci network subnet get --subnet-id "$SUBNET_ID" --query 'data."route-table-id"' --raw-output)
  if oci network route-table get --rt-id "$RT" --query 'data."route-rules"[]."network-entity-id"' 2>/dev/null | grep -q internetgateway; then
    ok "라우트 테이블에 인터넷 게이트웨이 경로 있음"
  else
    bad "이 서브넷의 라우트 테이블에 인터넷 게이트웨이 경로가 없음 → 공인 IP로 접속 불가"
    info "콘솔: VCN → 라우트 테이블 → 0.0.0.0/0 → 인터넷 게이트웨이 규칙 추가"
  fi
else
  info "퍼블릭 서브넷이 없습니다. VCN/IGW/라우트/서브넷을 새로 구성해야 합니다(전부 무료)."
  if confirm "VCN(arm-free-vcn), 인터넷 게이트웨이, 서브넷을 생성할까요?"; then
    VCN_ID=$(val oci network vcn list --compartment-id "$T" --display-name arm-free-vcn \
             --lifecycle-state AVAILABLE --query 'data[0].id' --raw-output)
    [ -z "$VCN_ID" ] && VCN_ID=$(val oci network vcn create --compartment-id "$T" --cidr-block 10.0.0.0/16 \
             --display-name arm-free-vcn --wait-for-state AVAILABLE --query 'data.id' --raw-output)
    [ -n "$VCN_ID" ] && ok "VCN 준비" || die "VCN 생성 실패 (한도 또는 권한 확인)"
    IGW_ID=$(val oci network internet-gateway list --compartment-id "$T" --vcn-id "$VCN_ID" --query 'data[0].id' --raw-output)
    [ -z "$IGW_ID" ] && IGW_ID=$(val oci network internet-gateway create --compartment-id "$T" --vcn-id "$VCN_ID" \
             --is-enabled true --display-name arm-free-igw --wait-for-state AVAILABLE --query 'data.id' --raw-output)
    [ -n "$IGW_ID" ] && ok "인터넷 게이트웨이 준비" || die "인터넷 게이트웨이 생성 실패"
    RT=$(val oci network vcn get --vcn-id "$VCN_ID" --query 'data."default-route-table-id"' --raw-output)
    SL=$(val oci network vcn get --vcn-id "$VCN_ID" --query 'data."default-security-list-id"' --raw-output)
    oci network route-table update --rt-id "$RT" --force --wait-for-state AVAILABLE \
      --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" >/dev/null 2>&1 \
      && ok "라우트 규칙(0.0.0.0/0 → IGW) 설정" || bad "라우트 규칙 설정 실패"
    SUBNET_ID=$(val oci network subnet create --compartment-id "$T" --vcn-id "$VCN_ID" --cidr-block 10.0.0.0/24 \
      --display-name arm-free-subnet --route-table-id "$RT" --security-list-ids "[\"$SL\"]" \
      --prohibit-public-ip-on-vnic false --wait-for-state AVAILABLE --query 'data.id' --raw-output)
    [ -n "$SUBNET_ID" ] && ok "퍼블릭 서브넷 생성(기본 보안목록: SSH 22 허용)" || die "서브넷 생성 실패"
  else
    bad "네트워크가 없어서 인스턴스를 만들 수 없습니다."
  fi
fi

# ---------- 5. 쿼터와 기존 인스턴스 ----------
sec "5. A1 쿼터와 기존 인스턴스"
for L in standard-a1-core-count standard-a1-memory-count; do
  R=$(oci limits resource-availability get --service-name compute --limit-name "$L" \
      --compartment-id "$T" --availability-domain "${ADS[0]}" 2>/dev/null)
  if [ -n "$R" ]; then
    AV=$(echo "$R" | grep '"available"' | head -1 | sed 's/[^0-9.]//g')
    info "$L 사용 가능: ${AV:-?}"
  else info "$L 조회 불가(권한 부족일 수 있음)"; fi
done
CNT=$(val oci compute instance list --compartment-id "$T" \
  --query 'length(data[?shape==`'"$SHAPE"'` && "lifecycle-state"!=`TERMINATED`])' --raw-output)
CNT="${CNT:-0}"
info "이미 만들어진 A1 인스턴스: ${CNT}개"

# ---------- 결과 요약 ----------
sec "구성 요약"
info "AD: ${ADS[*]}"
info "이미지: ${IMAGE_ID:0:40}..."
info "서브넷: ${SUBNET_ID:0:40}..."
echo; echo " 통과 $PASS / 실패 $FAIL"

if [ "$MODE" != "launch" ]; then
  if [ "$FAIL" -eq 0 ]; then
    echo " → 점검 통과. GitHub에는 인증 Secrets 5개만 등록하면 됩니다."
  else echo " → FAIL 항목을 해결한 뒤 다시 실행하세요."; exit 1; fi
  exit 0
fi

# ---------- 6. 생성 시도 (launch 모드) ----------
[ "$FAIL" -gt 0 ] && die "점검 실패로 생성을 시도하지 않습니다."
sec "6. 인스턴스 생성 시도"
if [ "$CNT" -gt 0 ]; then
  echo "  이미 A1 인스턴스가 있습니다. 중복 생성하지 않습니다."
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "created=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
META=$(printf '{"ssh_authorized_keys": "%s"}' "$SSH_PUB")
LOOP_MINUTES="${LOOP_MINUTES:-340}"   # 한 번 실행에서 반복 시도할 최대 시간(분). Actions 작업 한도 6시간보다 짧게
INTERVAL="${INTERVAL:-120}"           # 시도 간격(초)
END=$((SECONDS + LOOP_MINUTES * 60))
TRY=0
echo "  최대 ${LOOP_MINUTES}분 동안 ${INTERVAL}초 간격으로 반복 시도합니다."
while [ "$SECONDS" -lt "$END" ]; do
  for AD in "${ADS[@]}"; do
    TRY=$((TRY+1))
    echo "  [$(date '+%H:%M:%S')] 시도 #$TRY: $AD (${OCPUS} OCPU / ${MEM_GB} GB)"
    R=$(oci compute instance launch --compartment-id "$T" --availability-domain "$AD" \
        --shape "$SHAPE" --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEM_GB}" \
        --image-id "$IMAGE_ID" --subnet-id "$SUBNET_ID" --assign-public-ip true \
        --display-name "$NAME" --metadata "$META" 2>&1)
    if [ $? -eq 0 ]; then
      echo "  SUCCESS: 인스턴스 생성 요청 성공 → 콘솔에서 공인 IP 확인 후 워크플로를 끄세요."
      [ -n "${GITHUB_OUTPUT:-}" ] && echo "created=true" >> "$GITHUB_OUTPUT"
      exit 0
    fi
    MSG=$(echo "$R" | grep -E '"code"|"message"' | head -3)
    echo "$MSG" | sed 's/^/    /'
    if echo "$R" | grep -qiE 'out of host capacity|outofhostcapacity|out of capacity|InternalError|ServiceUnavailable'; then
      :   # 자원 부족 등 일시적 오류 → 계속 재시도
    elif echo "$R" | grep -qiE 'TooManyRequests|429'; then
      echo "    요청 제한 → 60초 추가 대기"; sleep 60
    else
      echo "  재시도해도 해결되지 않는 오류입니다(인증/한도/설정). 반복을 중단합니다."
      [ -n "${GITHUB_OUTPUT:-}" ] && echo "created=false" >> "$GITHUB_OUTPUT"
      exit 1
    fi
  done
  sleep "$INTERVAL"
done
echo "  이번 실행 시간이 끝났습니다. (총 ${TRY}회 시도, 생성 실패)"
[ -n "${GITHUB_OUTPUT:-}" ] && echo "created=false" >> "$GITHUB_OUTPUT"
exit 0
