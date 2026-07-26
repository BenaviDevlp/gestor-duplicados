# Gestor de duplicados seguro

Herramienta Bash para detectar archivos de contenido idéntico, conservar exactamente uno por grupo y trasladar únicamente las copias a una cuarentena restaurable. No elimina archivos y funciona en simulación salvo que se solicite expresamente `--apply`.

## Garantías de diseño

- Agrupa por **tamaño + SHA-256**, no solo por nombre.
- El primer archivo encontrado de cada grupo se marca como `ORIGINAL`; las restantes son `COPIA`.
- Rutas internas y manifiestos usan terminadores NUL, por lo que admiten espacios, tabuladores y saltos de línea.
- `quarantine` es simulación por defecto. Con `--apply` pide escribir `MOVER`, salvo que también se use `--yes` en automatización revisada.
- Cada sesión contiene `manifest.nul`, `source-root.nul`, `report.txt`, estado y archivos puestos en cuarentena.
- `restore` también simula por defecto y jamás sobrescribe un destino existente.
- Los temporales son privados y se eliminan con `trap`.

## Requisitos

Linux, Bash 4.2+ y utilidades GNU habituales: `find`, `sha256sum`, `stat`, `realpath`, `mktemp`, `mkdir`, `mv` y `cp`.

## Uso

```bash
chmod +x gestor-duplicados.sh
./gestor-duplicados.sh --help

# Analizar y mostrar un reporte; no mueve nada
./gestor-duplicados.sh scan /ruta/documentos --report ./duplicados.txt

# Previsualizar cuarentena; sigue sin mover nada
./gestor-duplicados.sh quarantine /ruta/documentos \
  --quarantine-dir /ruta/cuarentena

# Aplicar tras confirmación escrita
./gestor-duplicados.sh quarantine /ruta/documentos \
  --quarantine-dir /ruta/cuarentena --apply

# Previsualizar y luego aplicar una restauración
./gestor-duplicados.sh restore /ruta/cuarentena/session-AAAAmmddTHHMMSSZ-PID
./gestor-duplicados.sh restore /ruta/cuarentena/session-AAAAmmddTHHMMSSZ-PID --apply
```

`--yes` omite la confirmación únicamente cuando se combina con `--apply`. Revise siempre el reporte antes de usarlo.

## Reportes y recuperación

El reporte indica cantidad de archivos examinados, grupos duplicados y copias candidatas. Las rutas se representan con escape de shell (`%q`) para que incluso nombres con saltos de línea no rompan el formato visual.

Para restaurar, pase a `restore` el directorio exacto de la sesión mostrado al terminar. El programa valida que `manifest.nul` y `source-root.nul` sean archivos regulares, que cada copia pertenezca a `files/`, que la ruta de destino permanezca dentro de la raíz original y que ambas rutas correspondan. Un manifiesto incompleto o alterado se rechaza. Si ya existe un archivo en una ruta original, se informa un conflicto y no se sobrescribe. La sesión se conserva como registro; el programa no borra automáticamente directorios de cuarentena.

## Pruebas

```bash
bash tests/static.sh
```

La prueba valida sintaxis, ayuda y exactitud básica del reporte usando archivos temporales. No invoca `quarantine --apply`, `restore --apply` ni realiza movimientos.

## English summary

Safe Bash duplicate manager based on file size and SHA-256. It keeps exactly one original per duplicate group, defaults to dry-run, moves copies only after explicit opt-in, stores NUL-delimited restore manifests, reports paths safely, and restores without overwriting conflicts. Included tests perform no move operations.

## Licencia

MIT. Consulte [LICENSE](LICENSE).
