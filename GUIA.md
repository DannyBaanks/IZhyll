```bash
izhyll
```

**Regla de oro** — Aquí los programas sí se ejecutan. Usa solo comandos de confianza. La protección de archivos no cubre la red, los servicios del escritorio, los metadatos ni las salidas ya abiertas por la terminal que inició IZhyll.

## Entrar y salir

También puedes buscar **IZhyll** en el menú de aplicaciones. El lanzador abre la shell en el emulador de terminal de Linux. Al iniciarla desde el repositorio aparece este prompt.

```text
IZhyll  |  Landlock  |  help · exit
IZhyll [~/Development/ISyCo Git/IZhyll] >
```

La ruta depende de dónde la abras. Esta sesión real muestra la ayuda, el cambio de nombre del prompt y cómo volver a la shell anterior. Desde el lanzador se cierra la sesión de la ventana.

```text
IZhyll [~/Development/ISyCo Git/IZhyll] > help
IZhyll  |  Linux  |  Landlock
cd [dir|-]   pwd   export K=V   unset K   echo   history   help   exit [0..255]
PATH commands   |   &&   ||   ;   $NAME   $?   ~   quotes   # comments
No file creation, writable opens, removal or truncation. No job control.
In a terminal use Tab, arrows, Ctrl-C and Ctrl-D. Set IZHYLL_PROMPT to customize.
IZhyll [~/Development/ISyCo Git/IZhyll] > export IZHYLL_PROMPT='ISy'
ISy [~/Development/ISyCo Git/IZhyll] > cd src && pwd
/home/danny/Development/ISyCo Git/IZhyll/src
ISy [~/Development/ISyCo Git/IZhyll/src] > exit
```

Las flechas recorren hasta 500 entradas en memoria. Un espacio inicial excluye una línea del historial. Tab completa rutas. Ctrl-C cancela la línea o interrumpe el programa en primer plano. Ctrl-D en una línea vacía sale de la sesión.

## Ejecutar desde otra shell

```bash
izhyll -c 'echo hola | tr a-z A-Z'
```

```text
HOLA
```

Una variable conserva un argumento aunque contenga espacios. La comilla simple exterior protege el texto frente a la shell de origen.

```bash
izhyll -c 'export H="ISyCo Git"; printf "<%s>\n" $H'
```

```text
<ISyCo Git>
```

Para ejecutar el script incluido, sitúate en la carpeta del proyecto.

```bash
izhyll tests/hello.izh
```

```text
hello world
1
```

## Previsualizar argumentos sin ejecución

```bash
izhyll --preview-argv printf '%s\n' 'ISyCo Git' '$H' ''
```

```json
{"argv":[{"bytes":"printf","origin":"typed"},{"bytes":"%s\\n","origin":"typed"},{"bytes":"ISyCo Git","origin":"typed"},{"bytes":"$H","origin":"typed"},{"bytes":"","origin":"typed"}],"decision":"pending"}
```

Se conservan la ruta con espacio, el dólar y el argumento vacío. El programa no ejecutó printf.

## Inspeccionar palabras y operadores

```bash
izhyll --lex 'echo "$H" | wc'
```

```json
[{"kind":"word","start":0,"end":4},{"kind":"word","start":5,"end":9},{"kind":"pipe","start":10,"end":11},{"kind":"word","start":12,"end":14}]
```

| Resultado | Interpretación |
|---|---|
| `pending` | Plan sin autorización. No hay ejecución. |
| `word` | Palabra con las comillas y escapes originales. Los rangos cuentan bytes y excluyen el extremo final. |
| `newline`, `semicolon`, `pipe`, `pipe_pipe`, `and_and` | Operadores reconocidos. No se han construido procesos. |
| Salida 2 | Entrada rechazada o modo sin implementar. Consulta el diagnóstico en stderr. |
| 125 | Falló el aislamiento o la preparación del proceso. Verifica Landlock ABI 3 o superior. |
| 126 | Comando bloqueado o imposible de ejecutar. |
| 127 | No se encontró el programa. Comprueba PATH. |
| 130 | Interrupción por Ctrl-C. El prompt muestra el último código distinto de cero hasta que otro comando tenga éxito. |

## Límites y trampas

El modo interactivo y los scripts bloquean la creación, las aperturas para escritura, el borrado y el truncado mediante Landlock. Las herramientas que guardan cachés, editan archivos o instalan paquetes pueden fallar. Deja Bash como shell de inicio. No uses esta versión para ejecutar código ajeno ni para reemplazar /bin/sh.

El intérprete admite tuberías en primer plano, condiciones simples y variables. Faltan redirecciones, segundo plano, sustituciones, expansión de comodines y compatibilidad completa con Bash. Las variables ausentes producen un error. Un script leído por stdin espera hasta el final de la entrada.

El lexer acepta un subconjunto. No interpreta variables, globbing ni sustituciones. No valida la gramática completa. La vista JSON de argv exige UTF-8, aunque el constructor interno admite otros bytes. La shell anfitriona puede expandir `$H` si se omiten las comillas simples.

El binario se genera localmente. Para construirlo desde un clon consulta [las instrucciones de compilación](README.md).
