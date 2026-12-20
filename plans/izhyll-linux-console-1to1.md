# Plan — IZhyll Console: Consola Linux 1:1 con UI personalizable y núcleo agéntico

## Estado
READY — 8 milestones (M0–M7).

## Objetivo
Construir **IZhyll Console**, una aplicación nativa de emulador de terminal Linux en Zig 0.16 sobre el motor ya verificado de `IZhyll 1.0.0-rc1` (`1c039b8`), capaz de reemplazar 1:1 a GNOME Terminal / Konsole para ejecutar `codex`, `agy`, `claude`, `nvim`, `htop` y `tmux` sin perder fidelidad VT/teclado, pero con:
1. **Interfaz 100% personalizable sin pestañas arriba** (sidebar vertical colapsable, barra inferior minimalista o modo zen, splits binarios nativos y paleta de comandos vía `~/.config/izhyll/ui.json`).
2. **Integración nativa para agentes**: confinamiento **Linux Landlock ABI 3+** por panel, selector visual de modo (`readonly` / `workspace_safe` / `workspace_dev` + `--safe-delete`), inspector de recibos SHA-256 en vivo, alertas inmediatas de denegaciones de política y recuperación 1-clic con `undo`.
3. **Ejecución por swarms paralelos** usando `ops/codex_swarm_run.py` (`gpt-6-luna xhigh` enjaulado dentro del propio Landlock de IZhyll), con contratos congelados por oleada y cero solapamiento de archivos.

Criterio de éxito final observable: abrir `izhyll-console` en Ubuntu 24.04 (X11/Wayland), correr simultáneamente `codex`, `agy`, `claude` y una shell interactiva en paneles divididos sin pestañas superiores, pasar 100% la suite de paridad VT/TUI (`vttest` + sesiones reales + DEC 2026 + Kitty keyboard), mantener latencia de render p99 < 8 ms y demostrar 0 escapes Landlock con el Fuzzer Deletista.

## Evidencia inspeccionada
- `/home/danny/Development/ISyCo_Git/IZhyll/build.zig:1-27`: binario único `izhyll` en Zig 0.16.0 enlazando solo `libc` y `readline` (verificado en `1c039b8`, `135/135` tests Zig, `6/6` `cli.py`, `30/30` `shell.py`, `3/3` `ops/izhyll_client.py`, `200/200` `tests/fuzz_deletist.py`, CI GitHub Actions en verde).
- `/home/danny/Development/ISyCo_Git/IZhyll/src/execute.zig:313-324`: builtins actuales confirmados (`cd`, `pwd`, `export`, `unset`, `set`, `jobs`, `fg`, `bg`, `wait`, `kill`, `trash`, `undo`/`restore`, `trash-list`, `trash-purge`, `df`, `alias`, `unalias`, `trap`, `test`/`[`, `echo`, `workspace`, `policy`, `history`, `help`).
- Ausencias confirmadas en `/home/danny/Development/ISyCo_Git/IZhyll/src/` (conteo `ziggrep -cw` = `0`): `TIOCSWINSZ`, `SIGWINCH`, `openpty`, `xterm`, `2026`, `gtk`, `opengl`, `freetype`, `harfbuzz`, `getopts`. Ausentes también como builtins de shell: `source`/`.`, `eval`, `exec`, `shift`, `read`, `local`, `type`, `command`, `printf` builtin, `[[ ... ]]`, `$*`/`$@`.
- Entorno gráfico verificado en disco (`pkg-config --modversion`): sesión `ubuntu:GNOME` sobre `X11`, con headers de desarrollo YA instalados para `sdl2 2.30.0`, `opengl 4.5`, `glesv2 3.2`, `freetype2 26.1.20`, `fontconfig 2.15.0`, `harfbuzz 8.3.0`, `pangocairo 1.52.1`, `gtk4 4.14.5`, `x11 1.8.7`, `wayland-client 1.22.0`, `xkbcommon 1.6.0`. Ausencia confirmada: `vte-2.91` y `vte-2.91-gtk4` no están instalados (ni se requieren).
- Agentes CLI verificados en `PATH`: `/home/danny/.nvm/versions/node/v24.22.2/bin/codex`, `/home/danny/.local/bin/agy`, `/home/danny/.local/bin/claude`, `claude-dash`, `agy-dash`, `codex-dash`.
- Infraestructura de swarms verificada: `/home/danny/Development/ISyCo_Git/IZhyll/ops/codex_swarm_run.py` (enjaulado en Landlock de IZhyll) y `/home/danny/.local/bin/izhyll` (`1.0.0-rc1`, SHA-256 `1701c971c6ca7daef9164c44412928a69dc30876ce3a94e71513422368d4568b`).

## Alcance
- Motor de emulación de terminal 1:1 en Zig 0.16 (`VT500/xterm-256color/truecolor`, DEC mode `?2026` synchronized output, Kitty keyboard protocol `CSI u`, mouse SGR `?1006`, OSC 7/8/9/52/777, Unicode wide chars/graphemes, scrollback con reflow y búsqueda).
- Host PTY multiplexado (`openpty`, `TIOCSWINSZ`, `SIGWINCH`, `epoll`) con splits binarios y perfiles Landlock + recibos SHA-256 independientes por panel.
- Renderizador GPU acelerado (SDL2 + OpenGL + FreeType2 + Fontconfig + HarfBuzz) sin dependencia de VTE ni chrome de GNOME.
- UI totalmente configurable vía `~/.config/izhyll/ui.json` (sin pestañas arriba por defecto: sidebar lateral, barra inferior de estado/seguridad, modo zen, paleta de comandos, HUD de agentes y botón de `undo` de safe-trash).
- Paridad de shell diario en `IZhyll` (`source`, `eval`, `exec`, `shift`, `read`, `local`, `type`, `command`, `printf`, `[[ ]]`, `$@`/`$*`, historial persistente y completado avanzado) + puente opcional `bash` heredando Landlock por panel.
- Integración Linux 1:1 (`.desktop`, `x-terminal-emulator`, clipboard X11/Wayland, `xdg-open`, notificaciones desktop, drag-and-drop auto-citado) y suite de certificación con TUIs reales (`codex`, `agy`, `claude`, `vim`, `htop`, `tmux`).

## No objetivos
- No usar `libvte` ni embeber GTK Notebook con pestañas superiores fijas.
- No reemplazar `/bin/bash` como shell de login del sistema (`/etc/passwd`) de forma automática ni obligatoria.
- No construir un navegador web embebido ni un IDE de edición de código (es una consola/terminal agéntica ultrarrápida).
- No prometer aislamiento de red o VM completa con Landlock solo (el modelo de amenazas en `SECURITY.md` sigue vigente).
- No soportar Windows ni macOS en el emulador gráfico durante M0–M7 (Linux X11/Wayland primero).

## Milestones

### M0 — Contratos de Consola, Arquitectura GPU y Baseline (Coordinador)
- **Objetivo:** Congelar los contratos binarios y tipos Zig entre motor VT, host PTY, renderizador OpenGL, layout sin pestañas superiores y HUD de agentes, preparando `build.zig` con target opcional `izhyll-console` sin romper el binario ligero `izhyll`.
- **Rutas previstas:**
  - `docs/CONSOLE_SPEC.md`
  - `src/term/contracts.zig`
  - `build.zig` (opción `-Dconsole=true` o ejecutable separado `izhyll-console` que enlaza `SDL2`, `GL`, `freetype`, `fontconfig`, `harfbuzz`)
  - `ops/tasks/console_m1_*.md` (briefs congelados para Wave 5)
- **Pasos:**
  1. Definir en `src/term/contracts.zig` las estructuras `Cell` (codepoint/grapheme, fg/bg RGB/indexed, flags SGR), `GridMetrics`, `VtAction`, `KeyEvent`, `MouseEvent`, `PaneSecurityProfile`, `UiLayoutConfig` (con `tab_position = .sidebar_left | .sidebar_right | .bottom | .hidden`, default `.sidebar_left`).
  2. Documentar en `docs/CONSOLE_SPEC.md` la matriz exacta de secuencias VT/OSC/DEC requeridas por `codex`, `agy`, `claude`, `nvim` y `htop`.
  3. Añadir target `izhyll-console` en `build.zig` manteniendo `zig build` y `zig build test` del CLI `izhyll` 100% libres de dependencias gráficas.
- **Aceptación:** `zig build test` sigue pasando `135/135` + tests de `src/term/contracts.zig`, y `build.zig` detecta las librerías gráficas ya presentes en Ubuntu 24.04.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 --summary all`
- **Rollback:** `git revert <sha-M0>` (no toca ningún módulo existente de `src/` salvo `build.zig`).

### M1 — Motor VT/xterm 1:1 para TUIs Modernos (Swarm Wave 5: 4 workers `gpt-6-luna xhigh`)
- **Objetivo:** Implementar un emulador VT/xterm headless 100% fiel en Zig puro (cero dependencias gráficas, totalmente testeable en CI sin display) que soporte todas las secuencias modernas usadas por Codex, AGY, Claude Code, Neovim y htop.
- **Rutas previstas:**
  - Worker 1: `src/term/vt_parser.zig` (máquina de estados VT500/CSI/OSC/DCS, SGR truecolor/undercurl, DEC `?1049`, `?2004`, `?2026` synchronized output, `?1000/?1002/?1006` mouse, OSC 0/2/7/8/9/52/777)
  - Worker 2: `src/term/grid.zig` (pantalla primaria + alternativa, ring-buffer de scrollback 10k+ líneas, reflow al cambiar ancho, selección de texto y búsqueda)
  - Worker 3: `src/term/unicode.zig` (tablas WCWidth, caracteres anchos CJK/box-drawing/Nerd Fonts, grapheme clusters y combining marks)
  - Worker 4: `src/term/keyboard.zig` (codificador xterm + Kitty Keyboard Protocol `CSI u` para `Shift+Enter`, `Ctrl+Enter`, modificadores completos y bracketed paste)
  - Coordinador: `tests/term_oracle.py` (oráculo diferencial contra sesiones grabadas reales)
- **Pasos:**
  1. Lanzar los 4 workers en paralelo con `ops/codex_swarm_run.py --model gpt-6-luna --effort xhigh` repartidos entre cuentas al ~100%.
  2. Auditar e integrar los 4 módulos en `src/term/emulator.zig` (pegamento del parser sobre `Grid`).
  3. Grabar streams PTY reales de `codex`, `agy`, `claude`, `htop` y compararlos contra el oráculo de referencia (`pyte` / capturas de estado final de pantalla).
- **Aceptación:** 0 panics bajo fuzzing de bytes aleatorios/escapes truncados, renderizado exacto de cajas Unicode + truecolor + DEC `?2026` + `CSI u`, 100% tests unitarios y oráculo diferencial en verde.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 --summary all && python3 -I tests/term_oracle.py -v`
- **Rollback:** `git revert <sha-M1>` (aislado bajo `src/term/`).

### M2 — Host PTY Real, Multiplexor de Splits y Jaula Landlock por Panel (Swarm Wave 6: 3 workers `gpt-6-luna xhigh`)
- **Objetivo:** Dar vida a sesiones PTY reales multiplexadas con redimensionamiento (`TIOCSWINSZ`/`SIGWINCH`), árboles de splits binarios y perfiles de seguridad Landlock + recibos SHA-256 independientes por panel.
- **Rutas previstas:**
  - Worker 1: `src/term/pty.zig` (`posix_openpt`/`grantpt`/`unlockpt`, `setsid`, `TIOCSCTTY`, `TIOCSWINSZ`, `epoll` no bloqueante sobre N paneles, cierre limpio de grupos de procesos)
  - Worker 2: `src/term/mux.zig` (árbol binario de splits H/V redimensionables, múltiples workspaces/sesiones sin pestañas superiores, foco/navegación/zoom de panel)
  - Worker 3: `src/term/agent_watcher.zig` (monitor de recibos JSONL por panel, detección de denegaciones de política/`EACCES`, lectura de estado de proceso y RSS en `/proc/<pid>`, notificación de turno terminado)
- **Pasos:**
  1. Lanzar los 3 workers en paralelo con `ops/codex_swarm_run.py`.
  2. Integrar spawn de cada panel pudiendo elegir motor `izhyll` (en `readonly`, `workspace_safe` o `workspace_dev --safe-delete`) o `/bin/bash` **envuelto dentro del Landlock de IZhyll** (`izhyll --workspace-dev DIR -c 'exec /bin/bash'`).
  3. Verificar en tests headless que 2 paneles en la misma ventana tienen raíces Landlock distintas e independientes y que `SIGWINCH` propaga exactamente columnas/filas al hijo.
- **Aceptación:** 4 PTYs simultáneos activos con `epoll` sin fugas de fd, aislamiento Landlock verificado por panel (un panel `readonly` no escribe aunque otro panel sea `workspace_dev`), `agent_watcher` reporta alertas y RSS en tiempo real.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig test src/term/pty.zig -j1 && zig test src/term/mux.zig -j1 && zig test src/term/agent_watcher.zig -j1`
- **Rollback:** `git revert <sha-M2>`.

### M3 — Renderizador GPU 120 FPS, Atlas FreeType+HarfBuzz y Ventana Nativa (Swarm Wave 7: 3 workers `gpt-6-luna xhigh`)
- **Objetivo:** Construir el motor gráfico nativo de la consola en Zig + SDL2 + OpenGL + FreeType2 + Fontconfig + HarfBuzz con texto nítido, ligaduras, emoji, clipboard X11/Wayland y frame pacing sincronizado con DEC `?2026`.
- **Rutas previstas:**
  - Worker 1: `src/ui/font_atlas.zig` (Fontconfig discovery, FreeType2 rasterizer + subpixel/LCD, HarfBuzz shaping para ligaduras y fallback de emoji/símbolos, textura atlas dinámica con empaquetado por filas)
  - Worker 2: `src/ui/gl_renderer.zig` (shaders GLSL 330 core instanciados para celdas de fondo, glifos, cursores block/beam/underline, subrayados/undercurl y divisores de splits sin parpadeo)
  - Worker 3: `src/ui/window.zig` (ventana SDL2 X11/Wayland, HiDPI, eventos de teclado/IME/mouse/rueda, clipboard `CLIPBOARD`/`PRIMARY` + OSC 52, drag-and-drop de rutas auto-citadas, detección y clic de URLs con `xdg-open`)
- **Pasos:**
  1. Lanzar los 3 workers en paralelo con `ops/codex_swarm_run.py`.
  2. Integrar bucle de eventos híbrido (wakeup instantáneo por `epoll` de PTYs + eventos SDL2, 0% CPU en reposo cuando no hay salida).
  3. Verificar bajo `Xvfb` + headless GL / pantalla real que el render dibuja grids truecolor, box-drawing sin grietas y soporta copiar/pegar UTF-8 y redimensionar ventana sin artefactos.
- **Aceptación:** `izhyll-console` abre ventana nativa, corre `izhyll` interactivo + `htop` + `nvim` con TrueColor y ratón funcionando, uso de CPU < 1% en reposo y latencia de cuadro < 8 ms.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build console -Doptimize=ReleaseSafe -j1 && python3 -I tests/ui_smoke.py -v`
- **Rollback:** `git revert <sha-M3>` (el binario CLI `izhyll` queda intacto).

### M4 — Interfaz Personalizable "Zero-Top-Tabs" + HUD Agéntico (Swarm Wave 8: 4 workers `gpt-6-luna xhigh`)
- **Objetivo:** Entregar la interfaz a medida que reemplaza las pestañas superiores tradicionales por un diseño ergonómico y configurable pensado para dirigir múltiples agentes en paralelo.
- **Rutas previstas:**
  - Worker 1: `src/ui/config.zig` (cargador hot-reload de `~/.config/izhyll/ui.json`: posición de barra `sidebar_left`/`sidebar_right`/`bottom`/`hidden`, temas de color, fuentes, opacidad, keybindings y presets de agentes)
  - Worker 2: `src/ui/chrome.zig` (render de sidebar vertical con sesiones, indicador vivo `working`/`waiting`/`denied`, escudo Landlock `RO`/`SAFE`/`DEV`, barra inferior minimalista con CWD/git/trash-count, y modo zen sin barras)
  - Worker 3: `src/ui/palette.zig` (Command Palette `Ctrl+Shift+P` con búsqueda difusa: lanzar Codex/AGY/Claude Code enjaulados, cambiar layout/tema, dividir panel, abrir recibos con `df to-table`, ejecutar `undo` de safe-trash)
  - Worker 4: `src/ui/agent_hud.zig` (drawer lateral toggleable con stream de recibos SHA-256 del panel activo, alertas rojas instantáneas ante `policy denied` / `EACCES`, botón 1-clic de `undo` y resumen de uso/RAM por agente)
- **Pasos:**
  1. Lanzar los 4 workers en paralelo con `ops/codex_swarm_run.py`.
  2. Conectar `chrome.zig`, `palette.zig` y `agent_hud.zig` sobre `gl_renderer.zig` y `agent_watcher.zig`.
  3. Verificar hot-reload de `~/.config/izhyll/ui.json` (cambiar de sidebar izquierda a barra inferior o modo zen sin cerrar sesiones activas).
- **Aceptación:** Cero pestañas arriba por defecto; cambio de layout en vivo; alertas visuales al disparar un intento de `rm -rf` bloqueado en cualquier panel; botón/comando de `undo` restaura archivos borrados con `--safe-delete`.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 && python3 -I tests/ui_hud_test.py -v`
- **Rollback:** `git revert <sha-M4>`.

### M5 — Paridad Shell 1:1 en IZhyll + Puente Bash-en-Landlock (Swarm Wave 9: 3 workers `gpt-6-luna xhigh`)
- **Objetivo:** Cerrar las brechas restantes de la shell diaria para que el 99% de flujos de desarrollo Linux (scripts de entorno, NVM, venvs, autocompletado, historial) corran nativos en `IZhyll`, más un modo opt-in para correr `/bin/bash` protegido bajo Landlock en paneles que necesiten scripts legacy.
- **Rutas previstas:**
  - Worker 1: `src/builtins_ext.zig` (`source`/`.`, `eval`, `exec`, `shift`, `read [-r -p]`, `type`, `command`, `printf` builtin, `local` en funciones)
  - Worker 2: `src/test_ext.zig` (`[[ ... ]]` con `==` glob, `=~` regex y `&&`/`||`, más `$@`/`$*` preservando separación exacta de argumentos sin word-splitting)
  - Worker 3: `src/completion.zig` (historial persistente seguro en `~/.local/share/izhyll/history` con redacción de secretos + autocompletado de comandos en `$PATH`, rutas con espacios auto-citadas, builtins y ramas git)
- **Pasos:**
  1. Lanzar los 3 workers en paralelo con `ops/codex_swarm_run.py`.
  2. Integrar en `src/execute.zig`, `src/script.zig` y `src/shell.zig`.
  3. Verificar `source .venv/bin/activate`, funciones con `local`, `read -r`, `printf`, `[[ ... ]]` y que ninguna extensión rompe el Fuzzer Deletista (0 escapes).
- **Aceptación:** Scripts reales de activación de entorno y desarrollo corren en `izhyll`, historial persiste sin guardar credenciales, y el Fuzzer Deletista sigue en `200/200 PASS`.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 && python3 -I tests/shell.py -v && python3 -I tests/fuzz_deletist.py --cases 200 --seed 20261219 --json`
- **Rollback:** `git revert <sha-M5>`.

### M6 — Integración de Escritorio Linux 1:1 y Certificación con Codex, AGY y Claude Code (Swarm Wave 10: 3 workers `gpt-6-luna xhigh`)
- **Objetivo:** Integrar `izhyll-console` como terminal de primera clase en Ubuntu/GNOME y certificar su comportamiento real frente a las herramientas que Danny usa todos los días.
- **Rutas previstas:**
  - Worker 1: `ops/desktop_integration.py` (generación de `.desktop` con Desktop Actions, icono SVG/PNG, registro opcional `x-terminal-emulator`, notificaciones desktop vía `notify-send`/D-Bus en OSC 9/777)
  - Worker 2: `tests/tui_parity.py` (certificación PTY+VT con `vim`, `htop`, `tmux`, `codex`, `agy`, `claude` verificando `Shift+Enter`, `Ctrl+C`, `Ctrl+Z`, scroll, copiar/pegar, redimensionamiento y 0 corrupción de pantalla)
  - Worker 3: `ops/agent_profiles.json` (presets listos para lanzar `codex`, `agy`, `claude`, `isycode` y `bash-safe` en un clic desde la Command Palette con los `--allow-write` mínimos necesarios)
- **Pasos:**
  1. Lanzar los 3 workers en paralelo con `ops/codex_swarm_run.py`.
  2. Correr `tests/tui_parity.py` en la máquina real (bajo `Xvfb` y en sesión GNOME X11) y corregir cualquier glitch de escape/teclado detectado en `codex`, `agy` o `claude`.
  3. Validar que `gtk-launch izhyll-console` abre la consola con sidebar vertical, fuentes nítidas y acceso directo a agentes.
- **Aceptación:** `codex`, `agy`, `claude`, `nvim`, `htop` y `tmux` corren con paridad visual y de teclado 1:1 dentro de `izhyll-console`, cada uno aislado con Landlock según su preset.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && python3 -I tests/tui_parity.py -v`
- **Rollback:** `git revert <sha-M6>` y restaurar `gnome-terminal` en `x-terminal-emulator` si se registró.

### M7 — Empaquetado Release v2.0, Benchmarks y Publicación
- **Objetivo:** Medir rendimiento objetivo frente a GNOME Terminal + tmux, empaquetar binario `ReleaseSafe -Dcpu=baseline` + `.deb`/`AppImage`, actualizar `README.md`/`GUIA.md`/CI y etiquetar `v2.0.0`.
- **Rutas previstas:**
  - `tests/bench_console.py` (latencia input-to-render, throughput `cat` de 10 MB, RSS en reposo y con 4 paneles)
  - `ops/package_deb.py` (generación de paquete `.deb` reproducible con SHA-256)
  - `.github/workflows/ci.yml` (añadir job headless de `izhyll-console` + `term_oracle.py`)
  - `README.md`, `GUIA.md`, `LEDGER.md`
- **Pasos:**
  1. Ejecutar benchmarks reproducibles y registrar resultados crudos + SHA-256 en `evidence/console-v2/`.
  2. Construir binario final `ReleaseSafe -Dcpu=baseline` y paquete `.deb`.
  3. Actualizar documentación y assets `@2x` con capturas reales de `izhyll-console` (sidebar vertical + HUD de agentes + splits).
- **Aceptación:** Todos los gates (Zig unit tests + `cli.py` + `shell.py` + `izhyll_client.py` + `fuzz_deletist.py` + `term_oracle.py` + `tui_parity.py` + CI GitHub Actions) en 100% verde.
- **Prueba:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 && zig build console -Doptimize=ReleaseSafe -Dcpu=baseline -j1 && python3 -I tests/bench_console.py`
- **Rollback:** Mantener tag `v1.0.0-rc1` (`1c039b8`) intacto como versión CLI pura independiente.

## Dependencias
- `M0` → `M1` → `M2` → `M3` → `M4` → `M6` → `M7`
- `M0` → `M5` (independiente de la capa gráfica; puede ejecutarse en paralelo con `M2`/`M3`/`M4` si hay cupo de workers)
- `M5` → `M6` → `M7`
- Dependencias de sistema ya verificadas en disco: Zig 0.16.0, Linux kernel con Landlock ABI 3+, `libreadline-dev`, `libsdl2-dev`, `libgl-dev`, `libfreetype-dev`, `libfontconfig-dev`, `libharfbuzz-dev`, `libx11-dev`, `libxkbcommon-dev`.

## Riesgos
- **Riesgo:** Diferencias sutiles en secuencias VT/teclado (DEC `?2026`, Kitty `CSI u`, grapheme clusters/emoji) rompen el dibujo de TUIs complejos como `claude`, `codex` o `agy`.
  - **Mitigación:** Construir primero el motor VT headless en `M1` con `tests/term_oracle.py` sobre trazas reales grabadas de los 3 agentes antes de escribir un solo shader OpenGL.
- **Riesgo:** Fugas de memoria o uso alto de CPU/RAM al tener 4–8 agentes escupiendo texto en paralelo (riesgo real de OOM ya vivido en esta máquina).
  - **Mitigación:** Scrollback en ring-buffer de tamaño fijo acotado por panel, despertar por `epoll` (0% CPU en reposo), texturas de atlas acotadas con LRU, y `agent_watcher` mostrando RSS en vivo en la sidebar.
- **Riesgo:** Landlock bloquea alguna ruta auxiliar que necesita un TUI externo (`codex`, `agy`, `claude`) al abrirlo en un panel (como ya ocurrió con `/dev/ptmx` y `~/.gemini/antigravity-cli`).
  - **Mitigación:** Presets verificados en `M6` (`ops/agent_profiles.json`) con listas mínimas explícitas de `--allow-write`, probados uno por uno en `tests/tui_parity.py`.
- **Riesgo:** Scope creep intentando convertir `IZhyll` en un clones completo de Bash 5.2 o un IDE gráfico.
  - **Mitigación:** Mantener explícitos los No objetivos y ofrecer el puente `bash` dentro de Landlock para scripts legacy exóticos en lugar de reimplementar peculiaridades inseguras de Bash.

## Rollback global
El núcleo CLI/shell `IZhyll 1.0.0-rc1` (`1c039b8`, publicado en `https://github.com/DannyBaanks/IZhyll`) permanece intacto y separado de `src/term/` y `src/ui/`. Cualquier fallo crítico en la consola gráfica se revierte deshabilitando el target `izhyll-console` en `build.zig` y manteniendo `/usr/bin/gnome-terminal` + `~/.local/bin/izhyll` como entorno operativo sin pérdida de funcionalidad.

## Próximo paso
- **Primer paso:** Ejecutar **M0** creando `docs/CONSOLE_SPEC.md` y `src/term/contracts.zig` con los contratos congelados de `Cell`/`Grid`/`VtAction`/`UiLayoutConfig` (sidebar vertical por defecto, cero pestañas arriba) y preparar los 4 briefs de **Wave 5 (M1)** para lanzarlos en paralelo con `ops/codex_swarm_run.py` (`gpt-6-luna xhigh`).
- **Comando inicial:** `cd /home/danny/Development/ISyCo_Git/IZhyll && zig build test -j1 --summary all && izhyll --version`
