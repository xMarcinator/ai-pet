#!/usr/bin/env bash
# R15 (fnt-71) on Windows, run from Git Bash: mcp-memory.sh's paired method with the sampler for what Linux reads from
# /proc. Two pets of the same build, each in its own sandbox (AIPET_DATA_DIR, its own pipe, sandbox Claude and Codex
# folders): "on", with the listener on and an MCP client connected (mcp-client.sh hold), and "off", with its port held
# (sampler hold-port) so its listener can't start. Where mcp-memory.sh runs the two side by side, Windows can't: every
# pet takes the single-instance mutex Local\AiPetApp whatever AIPET_PIPE says, so the second would quit. Each pair runs
# them one after the other, alternating which goes first, through the same steps: SETTLE seconds, a reading ("idle"),
# then a hook body just under the 4 MiB cap (over HTTP to "on", through the hook exe and its pipe to "off"), and a
# reading every 10 s for 60 s. Each phase's two readings are then compared.
#
#   scripts/perf/mcp-memory-windows.sh [pairs] [pet exe] [aipet-hook exe] > results.tsv
# Prints: pair, phase, per pet working set kB and private kB, then on minus off for both. Judge R15 by the working
# set: on Windows private bytes are commit. Quit your own pet first (it holds the mutex). SAMPLER as in
# pet-bench-windows.sh. It also runs on Linux.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
exe=; [[ ${OS:-} == Windows_NT ]] && exe=.exe
pairs=${1:-3}
pet=${2:-$root/rust/target/release/AiPet$exe}
hook=${3:-$(dirname "$pet")/aipet-hook$exe}
settle=${SETTLE:-60}
port_on=${PORT_ON:-47751} port_off=${PORT_OFF:-47752}
phases=(idle big+0s big+10s big+20s big+30s big+40s big+50s big+60s)

if [[ -z ${SAMPLER:-} ]]; then
    if [[ ! -f $here/sampler/out/sampler.dll ]]; then
        command -v dotnet >/dev/null || { echo "the sampler needs the .NET 8 SDK (dotnet), or SAMPLER set" >&2; exit 2; }
        dotnet build -c Release -p:UseAppHost=false -o "$here/sampler/out" "$here/sampler/sampler.csproj" >/dev/null
    fi
    SAMPLER="dotnet $here/sampler/out/sampler.dll"
fi
# shellcheck disable=SC2086
sampler() { $SAMPLER "$@" | tr -d '\r'; }
os_pid() { if [[ -r /proc/$1/winpid ]]; then cat "/proc/$1/winpid"; else echo "$1"; fi; }
# a path as the pet reads it: Windows programs get C:\…, not Git Bash's /tmp/…
native() { if [[ $exe == .exe ]]; then cygpath -w "$1"; else echo "$1"; fi; }

box= pid= holder=
stop() {
    [[ -n $pid ]] && { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
    [[ -n $holder ]] && { kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; }
    pid= holder=
}
cleanup() {
    stop
    # the pet's files come free a moment after it has gone; a folder that won't go is reported, not fatal
    [[ -n $box ]] && { rm -rf "$box" 2>/dev/null || { sleep 2; rm -rf "$box" 2>/dev/null; } || echo "left behind: $box" >&2; }
    box=
}
trap cleanup EXIT

# measure <on|off>: one pet alone through the steps; leaves its working set and private kB per phase in ws_<name>
# and priv_<name>
measure() {
    local name=$1 port pipe dir os
    if [[ $name == on ]]; then port=$port_on; else port=$port_off; fi
    if [[ $exe == .exe ]]; then pipe="aipet-mcp-mem-$name-$$"; else pipe="$box/$name.sock"; fi
    dir=$box/$name
    mkdir -p "$dir/AiPet" "$dir/claude" "$dir/codex"
    printf '{"Pills":true,"OnTop":true,"Avatar":"Sprout","Music":false}\n' >"$dir/AiPet/config.json"
    if [[ $name == off ]]; then
        # shellcheck disable=SC2086
        $SAMPLER hold-port "$port" >/dev/null &
        holder=$!
        sleep 1
    fi
    AIPET_DATA_DIR="$(native "$dir/AiPet")" AIPET_PIPE="$pipe" AIPET_PORT=$port \
        CLAUDE_CONFIG_DIR="$(native "$dir/claude")" CODEX_HOME="$(native "$dir/codex")" \
        "$pet" >"$dir/pet.log" 2>&1 </dev/null &
    pid=$!
    sleep 5
    os=$(os_pid "$pid")
    if [[ $(sampler proc "$os" | awk '{ print $2 }') == gone ]]; then
        echo "the $name pet exited (is another pet running? it holds the mutex); its log: $dir/pet.log" >&2
        exit 1
    fi
    if [[ $name == on ]]; then
        grep -q "mcp: listening on 127.0.0.1:$port" "$dir/AiPet/aipet.log" || { echo "the on pet isn't listening" >&2; exit 1; }
        AIPET_DATA_DIR="$dir/AiPet" AIPET_PORT=$port "$here/mcp-client.sh" hold
    else
        grep -q "mcp: can't listen" "$dir/AiPet/aipet.log" || { echo "the off pet is listening" >&2; exit 1; }
    fi
    sleep "$settle"
    local -n ws=ws_$name priv=priv_$name
    ws=() priv=()
    read_now() {
        local _p cpu w p
        read -r _p cpu w p < <(sampler proc "$os")
        [[ $cpu == gone ]] && { echo "the $name pet exited; its log: $dir/pet.log" >&2; exit 1; }
        ws+=("$w") priv+=("$p")
    }
    read_now
    if [[ $name == on ]]; then
        AIPET_PORT=$port "$here/mcp-client.sh" big-body
    else
        "$here/mcp-client.sh" big-body-stdout | AIPET_PIPE="$pipe" AIPET_DATA_DIR="$(native "$dir/AiPet")" "$hook" \
            >/dev/null 2>&1 || true
    fi
    for t in 0 10 20 30 40 50 60; do
        read_now
        ((t < 60)) && sleep 10
    done
    stop
}

printf 'pair\tphase\ton_ws_kb\ton_private_kb\toff_ws_kb\toff_private_kb\tdiff_ws_kb\tdiff_private_kb\n'
for ((pair = 1; pair <= pairs; pair++)); do
    box=$(mktemp -d "${TMPDIR:-/tmp}/mcp-mem.XXXXXX")
    ws_on=() priv_on=() ws_off=() priv_off=()
    if ((pair % 2)); then measure on; measure off; else measure off; measure on; fi
    for i in "${!phases[@]}"; do
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pair" "${phases[$i]}" "${ws_on[$i]}" "${priv_on[$i]}" \
            "${ws_off[$i]}" "${priv_off[$i]}" $((ws_on[i] - ws_off[i])) $((priv_on[i] - priv_off[i]))
    done
    cleanup
done
