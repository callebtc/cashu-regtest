#!/bin/sh
export COMPOSE_PROJECT_NAME=cashu

SPARK_ADMIN_TOKEN=regtest-spark-admin-token
. ./bark/scripts.sh
. ./ldk/scripts.sh
. ./fees/scripts.sh

bitcoin-cli-sim() {
  docker exec cashu-bitcoind-1 bitcoin-cli -rpcuser=cashu -rpcpassword=cashu -regtest -rpcwallet=cashu "$@"
}

# args(i, cmd)
lightning-cli-sim() {
  i=$1
  shift # shift first argument so we can use $@
  docker exec cashu-clightning-$i-1 lightning-cli --network regtest "$@"
}

# args(i, cmd)
lncli-sim() {
  i=$1
  shift # shift first argument so we can use $@
  docker exec cashu-lnd-$i-1 lncli --network regtest --rpcserver=lnd-$i:10009 "$@"
}

ldk-cli-sim() {
  local container api_key
  container=$(docker compose ps -q ldk)
  if [ -z "$container" ]; then
    echo "ldk is not running" >&2
    return 1
  fi
  api_key=$(docker exec "$container" sh -c "od -A n -t x1 /data/regtest/api_key | tr -d ' \\n'")
  docker exec "$container" ldk-server-cli \
    --base-url localhost:3536 \
    --api-key "$api_key" \
    --tls-cert /data/tls.crt \
    "$@"
}

# args(i)
fund_clightning_node() {
  address=$(lightning-cli-sim $1 newaddr | jq -r .bech32)
  echo "funding: $address on clightning-node: $1"
  bitcoin-cli-sim -named sendtoaddress address=$address amount=30 fee_rate=100 > /dev/null
}

# args(i)
fund_lnd_node() {
  address=$(lncli-sim $1 newaddress p2wkh | jq -r .address)
  echo "funding: $address on lnd-node: $1"
  bitcoin-cli-sim -named sendtoaddress address=$address amount=30 fee_rate=100 > /dev/null
}

# args(i, j)
connect_clightning_node() {
  pubkey=$(lightning-cli-sim $2 getinfo | jq -r '.id')
  lightning-cli-sim $1 connect $pubkey@cashu-clightning-$2-1:9735 | jq -r '.id'
}

# args(i)
clightning_create_rune() {
  lightning-cli-sim $1 createrune | jq -r '.rune' > ./data/clightning-$1/rune
}

# Pulls the images that compose would otherwise build from source and retags them to the exact
# local names the compose file expects, at which point compose finds them present and skips the
# build. Published by .github/workflows/images.yml; the tag is the content tag the compose file
# already carries, so a pull only misses when a pin moved and CI has not caught up.
#
# Every failure is a warning: an unpublished or private package, a network blip or a non-amd64 host
# all fall through to building, which still works. CASHU_REGTEST_IMAGE_PREFIX overrides the registry
# path; set it empty to never pull.
cashu-regtest-pull-images(){
  local prefix arch pull_profiles wanted image remote
  prefix="${CASHU_REGTEST_IMAGE_PREFIX-ghcr.io/callebtc/cashu-regtest}"
  if [ -z "$prefix" ]; then
    return 0
  fi
  # The published images are linux/amd64 only. Pulling them onto arm64 would succeed and then run
  # the whole stack emulated, which is worse than building native images once.
  arch=$(docker version --format '{{.Server.Arch}}' 2>/dev/null)
  if [ "$arch" != "amd64" ]; then
    echo "not pulling prebuilt images: docker server arch is '${arch:-unknown}', not amd64"
    return 0
  fi
  # Same derivation as the images workflow, and it honors COMPOSE_PROFILES, so only the images the
  # enabled profiles actually need are pulled. Include one-shot test runner profiles paired with
  # enabled stacks (spark-test, arkade-test) so they reuse prebuilt images too. Deduplicated by
  # image name.
  pull_profiles="${COMPOSE_PROFILES:-}"
  case ",$pull_profiles," in
    *,spark-test,*) ;;
    *,spark,*) pull_profiles="${pull_profiles},spark-test" ;;
  esac
  case ",$pull_profiles," in
    *,arkade-test,*) ;;
    *,arkade,*) pull_profiles="${pull_profiles},arkade-test" ;;
  esac
  wanted=$(COMPOSE_PROFILES="$pull_profiles" docker compose config --format json 2>/dev/null \
    | jq -r '[ .services | to_entries[] | select(.value.build != null) ]
             | group_by(.value.image) | map(.[0].value.image) | .[]' 2>/dev/null)
  if [ -z "$wanted" ]; then
    echo "not pulling prebuilt images: found no buildable services in docker-compose.yml" >&2
    return 0
  fi
  echo "checking for prebuilt images under $prefix"
  for image in $wanted; do
    # A local image wins, so a repeat run costs no registry round trip.
    if docker image inspect "$image" > /dev/null 2>&1; then
      echo "  $image is already present locally"
      continue
    fi
    remote="$prefix/$image"
    echo "  pulling $remote"
    if docker pull --quiet --platform linux/amd64 "$remote" > /dev/null 2>&1 \
      && docker tag "$remote" "$image"; then
      echo "    tagged as $image"
    else
      echo "  warning: could not pull $remote; compose will build $image from source" >&2
    fi
  done
  return 0
}

cashu-regtest-start(){
  if ! command -v jq &> /dev/null
  then
      echo "jq is not installed"
      exit
  fi
  if ! command -v docker &> /dev/null
  then
      echo "docker is not installed"
      exit
  fi
  if ! command -v docker version &> /dev/null
  then
      echo "dockerd is not running"
      exit
  fi
  cashu-regtest-stop || return 1
  cashu-regtest-pull-images
  docker compose up -d --remove-orphans || return 1
  cashu-regtest-init
}

cashu-regtest-start-log(){
  cashu-regtest-stop || return 1
  docker compose up --remove-orphans || return 1
  cashu-regtest-init
}

cashu-regtest-stop(){
  docker compose --profile "*" down --volumes || return 1
  # clean up lightning node data
  docker run --rm -v "$(pwd)/data:/data" alpine rm -rf /data/clightning-1 /data/clightning-2 /data/clightning-3 /data/lnd-1 /data/lnd-2 /data/lnd-3 /data/boltz/boltz.db
  # recreate lightning node data folders preventing permission errors
  mkdir -p ./data/clightning-1 ./data/clightning-2 ./data/clightning-3 ./data/lnd-1 ./data/lnd-2 ./data/lnd-3
}

cashu-regtest-restart(){
  cashu-regtest-stop
  cashu-regtest-start
}

cashu-bitcoin-init(){
  echo "init_bitcoin_wallet..."
  local wallet_ready=false
  for i in $(seq 1 10); do
    if bitcoin-cli-sim createwallet cashu; then
      wallet_ready=true
      break
    fi
    sleep 1
  done
  if [ "$wallet_ready" != true ]; then
    echo "failed to initialize the Bitcoin wallet" >&2
    return 1
  fi
  # The provider validates its payout wallet at boot, before Spark funding.
  if [ "${CASHU_SPARK_REGTEST:-false}" = "true" ]; then
    bitcoin-cli-sim createwallet ssp-withdrawals >/dev/null || return 1
  fi
  echo "mining 150 blocks..."
  bitcoin-cli-sim -generate 150 > /dev/null
}

cashu-regtest-init(){
  cashu-bitcoin-init || return 1
  cashu-lightning-sync || return 1
  cashu-lightning-init || return 1
  cashu-ldk-init || return 1
  cashu-fees-init || return 1
  if [ "${CASHU_SPARK_REGTEST:-false}" = "true" ]; then
    cashu-spark-init || return 1
  fi
  if [ "${CASHU_BARK_REGTEST:-false}" = "true" ]; then
    cashu-bark-init || return 1
  fi
}

cashu-spark-init(){
  wait-for-spark-keyshares || return 1
  withdrawal_address=$(docker exec cashu-bitcoind-1 bitcoin-cli -regtest -rpcuser=cashu -rpcpassword=cashu \
    -rpcwallet=ssp-withdrawals getnewaddress '' bech32m) || return 1
  bitcoin-cli-sim -named sendtoaddress address="$withdrawal_address" amount=1 fee_rate=100 >/dev/null || return 1
  wait-for-spark-ssp || return 1
  wait-for-spark-electrs || return 1
  cashu-spark-fund-ssp || return 1
}

wait-for-spark-keyshares(){
  echo "waiting for Spark signing keyshares..."
  for attempt in $(seq 1 120); do
    ready=true
    for i in 0 1 2; do
      count=$(docker compose exec -T spark-postgres psql \
        -U postgres -d "sparkoperator_$i" -tAc \
        "SELECT count(*) FROM signing_keyshares WHERE status = 'AVAILABLE';" \
        2>/dev/null | tr -d '[:space:]')
      case "$count" in
        ''|*[!0-9]*|0) ready=false ;;
      esac
    done
    if [ "$ready" = "true" ]; then
      echo "Spark signing keyshares are ready"
      return
    fi
    sleep 5
  done
  echo "timed out waiting for Spark signing keyshares" >&2
  return 1
}

wait-for-spark-ssp(){
  echo "waiting for open-ssp..."
  for attempt in $(seq 1 120); do
    if curl --fail --silent --max-time 5 http://127.0.0.1:5000/health > /dev/null; then
      status=$(curl --fail --silent --max-time 15 \
        -H "Authorization: Bearer $SPARK_ADMIN_TOKEN" \
        http://127.0.0.1:5000/status 2>/dev/null) || status=""
      public_identity=$(curl --fail --silent --max-time 5 \
        http://127.0.0.1:5000/identity 2>/dev/null | jq -r '.identityPublicKey // empty')
      status_identity=$(printf '%s' "$status" | jq -r '.ssp_identity_pubkey // empty' 2>/dev/null)
      wallet_identity=$(printf '%s' "$status" | jq -r '.spark.identity_pubkey // empty' 2>/dev/null)
      ldk_mode=$(printf '%s' "$status" | jq -r '.ldk_mode // empty' 2>/dev/null)
      spark_error=$(printf '%s' "$status" | jq -r '.spark_error // empty' 2>/dev/null)
      if [ "$ldk_mode" = "live" ] \
        && [ -n "$public_identity" ] \
        && [ "$public_identity" = "$status_identity" ] \
        && [ "$public_identity" = "$wallet_identity" ] \
        && [ -z "$spark_error" ]; then
        echo "open-ssp is live with identity $public_identity"
        return
      fi
    fi
    sleep 5
  done
  echo "timed out waiting for a live open-ssp" >&2
  return 1
}

wait-for-spark-electrs(){
  echo "waiting for Spark Esplora..."
  for attempt in $(seq 1 120); do
    if curl --fail --silent --max-time 5 \
      http://127.0.0.1:30000/blocks/tip/height > /dev/null; then
      echo "Spark Esplora is ready"
      return
    fi
    sleep 2
  done
  echo "timed out waiting for Spark Esplora" >&2
  return 1
}

cashu-spark-fund-ssp(){
  deposit_file=$(mktemp)
  # One coarse leaf deliberately exercises the SSP's durable change splitting.
  for amount_sats in 500000; do
    address=$(curl --fail --silent --max-time 30 -X POST \
      -H "Authorization: Bearer $SPARK_ADMIN_TOKEN" \
      http://127.0.0.1:5000/admin/spark/deposit-address | jq -er '.address') || {
        rm -f "$deposit_file"
        return 1
      }
    amount_btc=$(awk -v sats="$amount_sats" 'BEGIN { printf "%.8f", sats / 100000000 }')
    txid=$(bitcoin-cli-sim -named sendtoaddress \
      address="$address" amount="$amount_btc" fee_rate=100)
    printf '%s %s\n' "$txid" "$address" >> "$deposit_file"
  done

  bitcoin-cli-sim -generate 3 > /dev/null
  sleep 4

  while read -r txid address; do
    transaction_json=$(bitcoin-cli-sim getrawtransaction "$txid" true)
    transaction_hex=$(bitcoin-cli-sim getrawtransaction "$txid" false)
    vout=$(printf '%s' "$transaction_json" | jq -er --arg address "$address" \
      '.vout[] | select(.scriptPubKey.address == $address or ((.scriptPubKey.addresses // []) | any(. == $address))) | .n')
    body=$(jq -nc --arg transaction_hex "$transaction_hex" --argjson vout "$vout" \
      '{transaction_hex: $transaction_hex, vout: $vout}')
    curl --fail --silent --max-time 60 -X POST \
      -H "Authorization: Bearer $SPARK_ADMIN_TOKEN" \
      -H "Content-Type: application/json" \
      -d "$body" \
      http://127.0.0.1:5000/admin/spark/claim-deposit > /dev/null || {
        rm -f "$deposit_file"
        return 1
      }
  done < "$deposit_file"
  rm -f "$deposit_file"

  available=$(curl --fail --silent --max-time 15 \
    -H "Authorization: Bearer $SPARK_ADMIN_TOKEN" \
    http://127.0.0.1:5000/status | jq -r '.spark.available_sats // 0')
  if [ "$available" -le 0 ]; then
    echo "open-ssp has no available Spark liquidity after funding" >&2
    return 1
  fi
  echo "funded open-ssp with $available sats of Spark liquidity"
}

cashu-spark-e2e(){
  e2e_output_file=$(mktemp)
  if ! docker compose --profile spark --profile spark-test run --rm --no-deps spark-test \
    > "$e2e_output_file"; then
    cat "$e2e_output_file"
    rm -f "$e2e_output_file"
    return 1
  fi
  cat "$e2e_output_file"
  e2e_result=$(grep '^{.*"status":"PASS"' "$e2e_output_file" | tail -n 1)
  rm -f "$e2e_output_file"
  if [ -z "$e2e_result" ]; then
    echo "Breez SDK test did not emit a PASS result" >&2
    return 1
  fi

  payments=$(ldk-cli-sim list-payments --number-of-payments 1000) || return 1
  printf '%s' "$e2e_result" | jq -e '
    .settlements | length == 4 and
    (map([.peer, .direction]) | sort == [["cln","INBOUND"],["cln","OUTBOUND"],["lnd","INBOUND"],["lnd","OUTBOUND"]])' >/dev/null || return 1
  for index in 0 1 2 3; do
    record=$(printf '%s' "$e2e_result" | jq -c ".settlements[$index]")
    printf '%s' "$payments" | jq -e --argjson r "$record" '
      [.list[]? | select(.direction == $r.direction and .status == "SUCCEEDED"
        and .amount_msat == ($r.sats * 1000) and .kind.kind.bolt11.hash == $r.hash
        and (if $r.direction == "OUTBOUND" then .kind.kind.bolt11.preimage == $r.preimage else true end))]
      | length == 1' >/dev/null || {
        echo "LDK records disagree with Breez/Lightning settlement" >&2
        return 1
      }
  done

  wait-for-spark-swaps || return 1
  echo 'PASS: Breez/LDK settlements agree and all three operators have no incomplete primary/counter swaps'
}

wait-for-spark-swaps(){
  local attempt i unsettled ready
  # Wallet completion can precede the operators' final background transition.
  for attempt in $(seq 1 60); do
    ready=true
    for i in 0 1 2; do
      unsettled=$(docker compose exec -T spark-postgres psql \
        -U postgres -d "sparkoperator_$i" -tAc \
        "SELECT count(*) FROM transfers WHERE type IN ('PRIMARY_SWAP_V3', 'COUNTER_SWAP_V3') AND status <> 'COMPLETED';") || return 1
      unsettled=$(printf '%s' "$unsettled" | tr -d '[:space:]')
      case "$unsettled" in
        0) ;;
        ''|*[!0-9]*) echo "Invalid Spark operator $i settlement response" >&2; return 1 ;;
        *) ready=false ;;
      esac
    done
    [ "$ready" = true ] && return 0
    sleep 2
  done
  echo 'Timed out waiting for Spark primary/counter swaps to complete' >&2
  return 1
}

cashu-lightning-sync(){
  wait-for-clightning-sync 1 || return 1
  wait-for-clightning-sync 2 || return 1
  wait-for-clightning-sync 3 || return 1
  wait-for-lnd-sync 1 || return 1
  wait-for-lnd-sync 2 || return 1
  wait-for-lnd-sync 3 || return 1
}

cashu-lightning-init(){

  # create 10 UTXOs for each node
  for i in 0 1 2; do
    fund_clightning_node 1
    fund_clightning_node 2
    fund_clightning_node 3
    fund_lnd_node 1
    fund_lnd_node 2
    fund_lnd_node 3
  done

  echo "mining 3 blocks..."
  bitcoin-cli-sim -generate 3 > /dev/null

  cashu-lightning-sync

  channel_confirms=6
  channel_size=24000000 # 0.024 btc
  balance_size=12000000 # 0.12 btc
  balance_size_msat=12000000000 # 0.12 btc

  # lnd-1 -> lnd-2
  lncli-sim 1 connect $(lncli-sim 2 getinfo | jq -r '.identity_pubkey')@cashu-lnd-2-1 > /dev/null
  echo "open channel from lnd-1 to lnd-2"
  lncli-sim 1 openchannel $(lncli-sim 2 getinfo | jq -r '.identity_pubkey') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 1

  # lnd-1 -> lnd-3
  lncli-sim 1 connect $(lncli-sim 3 getinfo | jq -r '.identity_pubkey')@cashu-lnd-3-1 > /dev/null
  echo "open channel from lnd-1 to lnd-3"
  lncli-sim 1 openchannel $(lncli-sim 3 getinfo | jq -r '.identity_pubkey') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 1

  # lnd-1 -> cln-1
  lncli-sim 1 connect $(lightning-cli-sim 1 getinfo | jq -r '.id')@cashu-clightning-1-1 > /dev/null
  echo "open channel from lnd-1 to cln-1"
  lncli-sim 1 openchannel $(lightning-cli-sim 1 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 1

  # lnd-1 -> cln-2
  lncli-sim 1 connect $(lightning-cli-sim 2 getinfo | jq -r '.id')@cashu-clightning-2-1 > /dev/null
  echo "open channel from lnd-1 to cln-2"
  lncli-sim 1 openchannel $(lightning-cli-sim 2 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 1

  # lnd-1 -> cln-3
  lncli-sim 1 connect $(lightning-cli-sim 3 getinfo | jq -r '.id')@cashu-clightning-3-1 > /dev/null
  echo "open channel from lnd-1 to cln-3"
  lncli-sim 1 openchannel $(lightning-cli-sim 3 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 1

  # lnd-2 -> cln-2
  lncli-sim 2 connect $(lightning-cli-sim 2 getinfo | jq -r '.id')@cashu-clightning-2-1 > /dev/null
  echo "open channel from lnd-2 to cln-2"
  lncli-sim 2 openchannel $(lightning-cli-sim 2 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 2

  # lnd-3 -> cln-3
  lncli-sim 3 connect $(lightning-cli-sim 3 getinfo | jq -r '.id')@cashu-clightning-3-1 > /dev/null
  echo "open channel from lnd-3 to cln-1"
  lncli-sim 3 openchannel $(lightning-cli-sim 3 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 3

  # lnd-3 -> cln-1
  lncli-sim 3 connect $(lightning-cli-sim 1 getinfo | jq -r '.id')@cashu-clightning-1-1 > /dev/null
  echo "open channel from lnd-3 to cln-1"
  lncli-sim 3 openchannel $(lightning-cli-sim 1 getinfo | jq -r '.id') $channel_size $balance_size > /dev/null
  bitcoin-cli-sim -generate $channel_confirms > /dev/null
  wait-for-lnd-channel 3

  wait-for-clightning-channel 1
  wait-for-clightning-channel 2
  wait-for-clightning-channel 3

  # create rune for each clightning node
  clightning_create_rune 1
  clightning_create_rune 2
  clightning_create_rune 3

  cashu-lightning-sync

}

wait-for-lnd-channel(){
  while true; do
    pending=$(lncli-sim $1 pendingchannels | jq -r '.pending_open_channels | length')
    echo "lnd-$1 pendingchannels: $pending"
    if [[ "$pending" == "0" ]]; then
      break
    fi
    sleep 1
  done
}

wait-for-lnd-sync(){
  while true; do
    if [[ "$(lncli-sim $1 getinfo 2>&1 | jq -r '.synced_to_chain' 2> /dev/null)" == "true" ]]; then
      echo "lnd-$1 is synced!"
      break
    fi
    echo "waiting for lnd-$1 to sync..."
    sleep 1
  done
}

wait-for-clightning-channel(){
  while true; do
    pending=$(lightning-cli-sim $1 getinfo | jq -r '.num_pending_channels | length')
    echo "cln-$1 pendingchannels: $pending"
    if [[ "$pending" == "0" ]]; then
      if [[ "$(lightning-cli-sim $1 getinfo 2>&1 | jq -r '.warning_bitcoind_sync' 2> /dev/null)" == "null" ]]; then
        if [[ "$(lightning-cli-sim $1 getinfo 2>&1 | jq -r '.warning_lightningd_sync' 2> /dev/null)" == "null" ]]; then
          break
        fi
      fi
    fi
    sleep 1
  done
}

wait-for-clightning-sync(){
  local attempt info
  for attempt in $(seq 1 180); do
    if info=$(lightning-cli-sim "$1" getinfo 2>&1) && \
      printf '%s' "$info" | jq -e \
        '(.id | type == "string" and length > 0) and
         .warning_bitcoind_sync == null and .warning_lightningd_sync == null' > /dev/null 2>&1; then
      echo "cln-$1 is synced!"
      return 0
    fi
    echo "waiting for cln-$1 to sync..."
    sleep 1
  done
  echo "timed out waiting for cln-$1 to sync; last getinfo response: $info" >&2
  docker compose logs --tail=100 bitcoind "clightning-$1" >&2 || true
  return 1
}
