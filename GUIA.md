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
IZhyll [~/Development/ISyCo Git/IZhyll] > workspace
mode: workspace_safe
write_roots:
  - /home/danny/Development/ISyCo Git/IZhyll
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

El archivo de recibos se abre **antes** de activar Landlock con `O_CLOEXEC`, así que los procesos hijos nunca pueden alterarlo ni truncarlo. Las credenciales tipo `*_KEY=`, `*_TOKEN=`, `*_SECRET=` y `Bearer ...` se redactan automáticamente antes de calcular el hash. Cualquier cambio de un solo byte en el archivo hace que `--verify-receipts` falle con salida `2`.

## Diagnósticos sin ejecución

```bash
izhyll --preview-argv printf '%s\n' 'ISyCo Git' '$H' ''
izhyll --lex 'cat <in >out 2>&1 | wc'
```

## Límites actuales (pendientes para Bloques C y D)

- Faltan control de trabajos (`&`, `Ctrl-Z`, `fg/bg/jobs`), el modo JSONL `izhyll --agent` y funciones de recuperación/dataflow.
- Landlock no aísla red, IPC ni metadatos de archivos; usa solo programas de confianza y mantén `/bin/bash` como shell de login.
