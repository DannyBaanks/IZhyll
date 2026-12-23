```bash
izhyll                  # modo readonly por defecto (bloquea toda escritura y borrado)
izhyll -w               # modo workspace_safe en el directorio actual (escribe aquí, borrado bloqueado por kernel)
izhyll --workspace DIR  # modo workspace_safe acotado a DIR
izhyll -W               # modo workspace_dev en el directorio actual (dev completo aquí, resto del disco RO)
izhyll --workspace-dev DIR --receipts ./audit.jsonl
```

**Regla de oro** — Aquí los programas sí se ejecutan. La defensa en profundidad de IZhyll combina tres capas:
1. **Expansión sin word-splitting**: una variable `$H` con espacios (como `ISyCo Git`) **nunca** se parte en dos argumentos.
2. **Política con procedencia (`src/policy.zig`)**: rechaza antes de abrir archivos o hacer `fork` cualquier borrado con variable sin comillas (`rm -rf $H`), prefijo vacío (`rm -rf "$EMPTY/foo"`), destino fuera del workspace, ancestros protegidos (`/` o `$HOME`), wrappers (`env FOO=1 /usr/bin/rm`) y redirecciones fuera de alcance.
3. **Landlock ABI 3+ en el kernel (`src/sandbox.zig`)**: en `readonly` bloquea toda escritura/borrado; en `workspace_safe` permite escribir/redirigir solo dentro del workspace y bloquea todo borrado a nivel kernel (incluso desde Python/C); en `workspace_dev` confina escritura y borrado exclusivamente al workspace y mantiene todo lo demás en solo lectura.

## Entrar y salir

```text
IZhyll  |  Landlock:workspace_safe  |  help · workspace · exit
IZhyll [~/src/ISyCo Git/IZhyll] > workspace
mode: workspace_safe
write_roots:
  - /workspace/ISyCo Git/IZhyll
delete_roots: (none — kernel & policy blocked)
receipts: seq=0 head=0000000000000000
```

Builtins disponibles:
- `cd [dir|-]`, `pwd`, `echo [-n]`, `test` / `[ ... ]`, `true`, `false`, `return [code]`, `break [n]`, `continue [n]`, `history`, `help`, `exit [0..255]`
- `export K[=V] ...`, `unset K ...`, asignaciones locales `X='ISyCo Git'` y temporales por comando `FOO=bar cmd`
- `workspace` / `policy`: muestra el modo activo, las raíces autorizadas y la cabeza de la cadena de recibos

## Control de flujo, globbing seguro, aritmética y `$(...)` (Bloque B)

```bash
izhyll --workspace . -c '
  for f in src/*.zig; do
    if [ -s "$f" ]; then echo "$f"; fi
  done | wc -l
'
izhyll -c 'X=6; Y=7; echo $((X * Y)) "$(printf "ISyCo Git")"'
```

- **Globbing seguro con procedencia (`*`, `?`, `[a-z]`, `[!a-z]`)**: solo expande comodines sin comillas escritos literalmente; jamás hace globbing sobre el contenido de `$VAR` ni sobre cadenas citadas, ordena determinísticamente y falla cerrado (`NoGlobMatch`) si hay 0 coincidencias.
- **Aritmética entera verificada (`$((...))`)**: precedencia C/POSIX con chequeo de overflow, división entre cero y short-circuit (`0 && (1/0)` → `0`).
- **Sustitución de comandos (`$(...)`)**: hereda Landlock en el hijo, nunca aplica *word-splitting*, recorta `\n` finales y rechaza `rm -rf $(...)` sin comillas (`unquoted_cmd_sub_in_destructive`).
- **Control de flujo y funciones**: `if`/`elif`/`else`/`fi`, `for`/`in`/`do`/`done`, `while`/`until`, `case`/`in`/`esac`, `{ ...; }`, `! pipeline`, funciones `f() { ...; }` con `$1..$9`, `$#`, `return`, `break`, `continue` y redirecciones en bloques compuestos.

## Redirecciones y expansiones seguras

```bash
izhyll --workspace . -c 'X="ISyCo Git"; echo "$X" > nota.txt; echo "${X#ISyCo }" >> nota.txt; cat < nota.txt'
izhyll --workspace . -c 'python3 -c "import sys; sys.stderr.write(\"err\\n\")" 2>&1 | cat'
```

Expansiones soportadas (todas sin *word-splitting*):
- `$NAME`, `${NAME}`, `${NAME:-default}`, `${NAME-default}`, `${NAME:+alt}`, `${NAME:?msg}`, `${#NAME}`, `${NAME#prefijo}`, `${NAME%sufijo}`
- Especiales: `$?`, `$$`, `$#`, `$0`, `$1`..`$9`, `~`
- Las variables inexistentes fallan con error (`UnsetParameter`) salvo que uses `${VAR:-default}` explícitamente.

## Recibos encadenados con SHA-256

```bash
izhyll --workspace . --receipts /tmp/izhyll-audit.jsonl -c 'echo ADAPTION_API_KEY=sk-123; rm nope'
izhyll --verify-receipts /tmp/izhyll-audit.jsonl
```

El archivo de recibos se abre **antes** de activar Landlock con `O_CLOEXEC`, así que los programas que ejecutas no heredan el descriptor. Guárdalo **fuera** del workspace: si queda dentro, cualquier programa con permiso de escritura ahí puede modificarlo. También se registra lo que corre en `( )`, `$( )`, pipelines y `&`; varias sesiones pueden compartir el archivo, y si ya existe y no termina en un recibo válido, IZhyll se niega a usarlo. Las credenciales tipo `*_KEY=`, `*_TOKEN=`, `*_SECRET=` y `Bearer ...` se redactan automáticamente antes de calcular el hash. Cualquier cambio de un solo byte en el archivo hace que `--verify-receipts` falle con salida `2`.

## Diagnósticos sin ejecución

```bash
izhyll --preview-argv printf '%s\n' 'ISyCo Git' '$H' ''
izhyll --lex 'cat <in >out 2>&1 | wc'
```

## Modo Agente (`--agent`), control de trabajos, heredocs y Fuzzer Deletista (Bloque C)

```bash
# Protocolo JSONL v1 para agentes dentro de Landlock + recibos SHA-256
printf '{"v":1,"id":"1","action":"exec_argv","argv":["/usr/bin/printf","<%%s>\\n","ISyCo Git"]}\n' \
  | izhyll --workspace-dev . --receipts /tmp/agent.jsonl --agent

# Heredocs y here-strings funcionan incluso en modo readonly (memfd_create/pipe, cero /tmp)
izhyll -c $'WHO="ISyCo Git"\ncat <<EOF\nhola $WHO $((2+3))\nEOF\ncat <<< "inline:$WHO"'

# Subshells, set -euo pipefail y control de trabajos
izhyll -c 'set -euo pipefail; ( cd src; pwd ); sleep 5 & jobs; kill -TERM %1; wait %1 || true'

# Fuzzer Deletista diferencial (Bash vs IZhyll + oráculo Landlock en /tmp desechable)
python3 -I tests/fuzz_deletist.py --cases 200 --seed 20261219 --json
```

- **`izhyll --agent`**: atiende peticiones JSONL v1 (`ping`, `workspace`, `preview`, `exec_argv` sin parsing de shell, `exec_shell` con motor IZhyll) heredando Landlock, con timeout (mata la sesión completa, incluidos los trabajos en segundo plano, y retorna `124`), tope de salida y recibo SHA-256 por llamada.
- **Control de trabajos**: `&`, `$!`, `jobs`, `fg`, `bg`, `wait`, `kill` con grupos de procesos aislados.
- **Heredocs / here-strings / subshells / `set`**: `<<EOF`, `<<'EOF'`, `<<-EOF`, `<<<`, `( ... )` y `set -e`/`-u`/`-o pipefail`/`--`.
- **Regresiones verificadas**: `CLAUDE-INCIDENT-20261217-001` (Opus 5.5) y `CLAUDE-INCIDENT-20261219-002` (Sonnet 5.5, 3 workers ZiGit), más el **Fuzzer Deletista** con 0 escapes.

## Recuperación acotada, Dataflow tipado, perfiles y cliente Python (Bloque D)

```bash
# Papelera acotada y undo dentro del workspace (con --safe-delete incluso `rm` se puede deshacer)
izhyll --workspace-dev . --safe-delete -c 'rm -rf "tmp-dir" && trash-list && undo'
# Con --safe-delete se rechazan find -delete, find -exec rm y xargs rm. Ojo: lo que borre otro programa
# (/bin/sh -c 'rm x', python3, git clean), shred y truncate NO pasa por la papelera.
# workspace_dev y los presets --claude/--codex/--agy no arrancan si la carpeta es $HOME: entra a tu proyecto,
# o usa `izhyll-console -W /ruta/proyecto --claude`. Para forzarlo: --allow-home-workspace.

# Pipelines de dataflow nativos (`df`) sobre JSONL/CSV — funcionan en modo readonly Landlock
izhyll -c 'cat audit.jsonl | df where decision == deny | df select seq reason cwd | df to-table'

# Alias, traps y perfiles declarativos .izhyll.json (nunca debilitan un flag CLI más estricto)
izhyll --profile .izhyll.json -c 'alias ll="ls -la"; trap "echo fin" EXIT; ll'

# Cliente Python persistente cero-dependencias para enchufar agentes a `izhyll --agent`
python3 -I ops/izhyll_client.py --self-test
```

- **Recuperación acotada (`src/trash.zig`)**: `trash`, `undo`/`restore [--force] [id|last]`, `trash-list`, `trash-purge [keep]` y `--safe-delete` guardando objetos en `.izhyll-trash/` con manifiesto JSONL + SHA-256 y cuotas acotadas (`256` entradas / `64 MiB`), sin seguir symlinks fuera del workspace.
- **Dataflow tipado (`src/dataflow.zig`)**: `df from-csv`, `to-csv`, `to-table`, `where`, `select`, `sort-by`, `group-count`, `stats` en memoria y a velocidad nativa.
- **Perfiles, alias y traps (`src/profile.zig`)**: `alias`/`unalias` con detección de ciclos, `trap` (`EXIT`, `ERR`, señales) y `--profile .izhyll.json` con endurecimiento monotónico: sus rutas `allow_write` y `receipts` deben quedar dentro del workspace; para otras rutas usa tú `--allow-write` o `--receipts`.

## IZhyll Console (`v1.0.0`) — Terminal GPU Zero-Top-Tabs y Paridad Shell 1:1

```bash
# Compilar la consola gráfica nativa (SDL2 + OpenGL 3.3 + FreeType2 + Fontconfig + HarfBuzz)
zig build console -Doptimize=ReleaseSafe -Dcpu=baseline -j1

# Abrir la consola con tema Nebius, sidebar vertical (cero pestañas arriba) y Agent HUD
./zig-out/bin/izhyll-console --theme nebius --hud --workspace-dev "$PWD"

# Instalar lanzador .desktop e icono SVG en Ubuntu/GNOME
python3 -I ops/desktop_integration.py --install --bin "$HOME/.local/bin/izhyll-console"

# Construir paquete .deb reproducible (`izhyll` + `izhyll-console` + perfiles + .desktop)
python3 -I ops/package_deb.py --version 1.0.0 --out dist/izhyll-console_1.0.0_amd64.deb
```

- **Atajos de `izhyll-console`**: `Ctrl+Shift+P` (Command Palette difusa), `Ctrl+Shift+A` (Agent HUD con recibos SHA-256 en vivo y botón `[Undo N]`), `Ctrl+Shift+B` (rotar barra `sidebar_left → sidebar_right → bottom → hidden` zen), `Ctrl+Shift+D`/`E` (splits vertical/horizontal), `Ctrl+Shift+T` (nuevo workspace), `Ctrl+Shift+Z` (zoom), `Ctrl+Shift+U` (`undo` safe-trash). Historial de pantalla: rueda del ratón, `Shift+RePág`/`AvPág` y `Ctrl+Shift+Inicio`/`Fin`; al escribir vuelve al final (`Shift+rueda` si el programa captura el ratón).
- **Prompt**: la ruta sale en color y el código de error (`!1`) en rojo. `NO_COLOR=1` lo deja sin color e `IZHYLL_PROMPT` cambia el nombre.
- **Barra lateral**: agrupa las sesiones en *Te esperan* (un agente o programa que ya calló y necesita respuesta, con el tiempo que lleva), *Trabajando* y *Terminales*. El botón de la esquina la encoge a iconos (`"sidebar_compact": true` en `ui.json` para abrirla así). El candado marca las sesiones de solo lectura.
- **claude-dash y agy-dash**: si están instalados, la barra muestra el título que les diste a sus sesiones, qué tan lleno está su contexto (ámbar desde 80 %) y el grupo *Dormidas* con las hibernadas. Solo consulta `status --json`, cada 15 s con un agente suyo abierto y cada minuto sin él. Un clic en una dormida la despierta en su carpeta, dentro de la protección. No abre las que trabajaban en todo `$HOME`: esas, desde su dash. Con un claude-dash que tenga `run --izhyll`, Claude se abre con su supervisor fuera de la protección y solo Claude dentro, así que vuelve solo después de compactar desde el panel de claude-dash (`c`); con uno anterior, Claude se abre directo y sus dormidas no responden al clic. Si AGY tenía una pestaña 💤 en agy-dash, ciérrala: despertarla también ahí abriría la conversación dos veces.
- **Elegir carpeta**: `＋` ofrece Claude, Codex, AGY o Terminal en la carpeta que muestra; *Cambiar* abre la ventana de carpetas de GNOME (`zenity`). La ruta que está sobre la terminal también es un botón (`Ctrl+Shift+O`): si la terminal está libre hace `cd`; si está ocupada, o solo puede escribir en otra carpeta, ofrece una sesión nueva ahí. Claude y Codex solo escriben en la carpeta elegida; en `$HOME` piden primero un proyecto. `izhyll-console CARPETA` (o `--cwd CARPETA`) abre la consola en ese lugar, y dentro de la terminal `ruta [CARPETA]` abre la misma ventana y hace `cd`.
- **Panel de claude-dash**: `＋` → *Panel de claude-dash* lo abre en una sesión marcada *Sin protección*, en ámbar. Es la única que corre fuera de IZhyll, porque el panel guarda su estado en `~/.local/state`, donde una terminal protegida no puede escribir. Solo se abre con ese clic, y una sola vez: el siguiente te lleva a él. Las sesiones que abras **desde el panel** tampoco tienen la protección de IZhyll; las de `＋` sí. Si ya tienes el panel en otra terminal, verás el mismo en las dos.
- **Franja sobre la terminal**: título, carpeta y rama, memoria de todos los procesos de la sesión, bloqueos, `Deshacer (N)` y permiso; la lupa abre los comandos y el último botón, el Agent HUD.
- **Botón de permiso** (`Solo lectura` / `Puede editar`, o *Switch Read Only / Can Edit* en la paleta): cambia la terminal entre no escribir nada y escribir solo en su carpeta, con lo borrado en la papelera segura. Landlock no se puede aflojar en un proceso en marcha, así que IZhyll pone un shell nuevo en el mismo sitio: se conservan la pantalla, la carpeta y el historial, pero no las variables ni los alias. Si hay algo corriendo no lo toca y avisa. Desde tu carpeta personal pide antes un proyecto. Los agentes abiertos con `＋` conservan su permiso.
- **Agent HUD** (`Ctrl+Shift+A`): permiso, memoria y bloqueos de cada panel; un clic en la tarjeta lleva a él. Debajo, los recibos del registro, que solo existen si abriste con `--receipts ARCHIVO`. Todos los paneles comparten ese archivo, así que cada uno muestra las cuentas del archivo entero.
- **Franja e idioma**: `"status_bar_bottom": false` oculta la franja. Los textos salen en español o inglés según `LANG`.
- **Barra inferior** (solo con `"tab_position": "bottom"`): muestra la carpeta y, si es un repositorio, la rama de git (o el commit corto si no hay rama). `Undo (N)` aparece solo si la papelera tiene algo; los contadores de recibos, solo si hay alguno.
- **Estado de cada panel**: `idle` (la shell espera en el prompt), `working` (hay un comando corriendo, aunque no imprima nada), `waiting` (un agente, editor o petición de contraseña lleva 1.5 s callado: probablemente te espera a ti), `denied` y `exited`.
- **Hot-reload**: edita `~/.config/izhyll/ui.json` (temas `midnight`/`nebius`/`nord`/`gruvbox`/`paper`, `tab_position`, fuente) y la consola recarga en vivo sin cerrar tus sesiones.
- **Emoji y acentos**: los emojis compuestos (familias, tonos de piel, banderas, teclas), `⚠️` y las letras con acento combinado ocupan un solo carácter y se copian completos. Un programa que calcule anchos con `wcwidth` clásico, como la edición de línea de bash, puede contar más columnas en los compuestos. El árabe, el hebreo y el hindi todavía no se ordenan ni se unen bien.
- **Builtins diarios 1:1 (M5)**: `source`/`.`, `eval`, `exec`, `shift`, `read [-r -p -n]`, `printf`, `type`, `command`, `local` en funciones, `[[ ... ]]` con glob `==` y regex Thompson-NFA `=~` (`$BASH_REMATCH_0..N`), `"$@"` sin word-splitting, e historial persistente en `~/.local/share/izhyll/history` con redacción automática de credenciales (también en `--readonly`; una línea que empieza con espacio no se guarda).

## Límites conocidos

- Un servicio que ya corre fuera de IZhyll (`systemd-run --user`, Docker, D-Bus, un servidor `tmux` abierto) puede escribir o borrar a petición de un comando confinado. Landlock no lo impide: IZhyll frena accidentes, no a un programa que busca escapar. Detalle en `SECURITY.md`.
- Landlock no aísla red, IPC ni metadatos de archivos; usa solo programas de confianza y mantén `/bin/bash` como shell de login.
