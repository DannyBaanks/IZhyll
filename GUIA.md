```bash
./zig-out/bin/izhyll --preview-argv printf '%s\n' 'ISyCo Git' '$H' ''
```

**Regla de oro.** Este prototipo local solo inspecciona datos. La shell desde la que lo invocas sí interpreta su propia línea antes de pasar argumentos. Usa comillas simples para entregar texto literal. No pegues operaciones destructivas ni sustituciones de comandos.

## Previsualizar argumentos

Ejecuta el comando de arriba desde el repositorio de IZhyll. Salida observada en Linux con Zig 0.16.0.

```json
{"argv":[{"bytes":"printf","origin":"typed"},{"bytes":"%s\\n","origin":"typed"},{"bytes":"ISyCo Git","origin":"typed"},{"bytes":"$H","origin":"typed"},{"bytes":"","origin":"typed"}],"decision":"pending"}
```

Se conservan la ruta con espacio, el dólar y el argumento vacío. El programa no ejecutó printf.

## Inspeccionar palabras y operadores

```bash
./zig-out/bin/izhyll --lex 'echo "$H" | wc'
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

## Límites y trampas

El lexer acepta un subconjunto. No interpreta variables, globbing ni sustituciones. No valida la gramática completa. La vista JSON de argv exige UTF-8, aunque el constructor interno admite otros bytes. La shell anfitriona puede expandir `$H` si se omiten las comillas simples.

El binario se genera localmente. Para construirlo desde un clon consulta [las instrucciones de compilación](README.md).
