set -euo pipefail
zig version
zig fmt --check build.zig src/*.zig tests/canary/*.zig
zig build test -j1 --summary all
zig build -j1 --summary all
python3 -I tests/cli.py -v
./zig-out/bin/izhyll --preview-argv printf '%s\n' 'ISyCo Git' '$H' ''
./zig-out/bin/izhyll --lex 'echo "$H" | wc'
