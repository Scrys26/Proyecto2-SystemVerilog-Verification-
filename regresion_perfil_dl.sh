#!/usr/bin/env bash
# Prueba aleatoria normal, con el perfil DL por defecto del proyecto.
# No cambia el DUT ni usa ARGS especiales en las corridas.
set -uo pipefail

first="${1:-8026}"
count="${2:-5}"

if [[ ! "$first" =~ ^[0-9]+$ || ! "$count" =~ ^[0-9]+$ || "$count" -lt 1 ]]; then
  echo "Uso: bash regresion_perfil_dl.sh [semilla_inicial] [cantidad]" >&2
  exit 2
fi

if [[ ! -f smoke_random_default.sh ]]; then
  echo "Falta smoke_random_default.sh en la raiz del proyecto" >&2
  exit 2
fi

mkdir -p smoke_random_default
previous='smoke_random_default/resultados.csv'
if [[ -f "$previous" ]]; then
  backup="smoke_random_default/resultados_previos_$(date +%Y%m%d_%H%M%S).csv"
  cp "$previous" "$backup" || exit 2
  echo "Guardado reporte anterior: $backup"
fi

export UART_SMOKE_TIMEOUT="${UART_SMOKE_TIMEOUT:-240}"
if bash smoke_random_default.sh "$first" "$count"; then
  result=0
else
  result=$?
fi

if [[ -f "$previous" ]]; then
  last=$((first+count-1))
  dest="smoke_random_default/resultados_${first}_${last}.csv"
  cp "$previous" "$dest" || exit 2
  echo "Reporte de esta corrida: $dest"

  python3 - "$previous" <<'PY'
import csv, sys
from collections import Counter
fn=sys.argv[1]
with open(fn, encoding='utf-8', newline='') as f:
    rows=list(csv.DictReader(f))

bins=Counter()
fails=[]
for r in rows:
    try: dl=int(r.get('dl',''))
    except ValueError:
        bins['DL no registrado']+=1
    else:
        if dl==0: bins['DL=0']+=1
        elif dl<=16: bins['DL=1..16']+=1
        elif dl<=256: bins['DL=17..256']+=1
        else: bins['DL=257..65535']+=1
    if r.get('resultado') != 'PASS':
        fails.append((r.get('semilla'),r.get('exit_code'),r.get('uvm_error'),r.get('dl')))

print('===== REGION DE DIVISORES =====')
for k in ['DL=0','DL=1..16','DL=17..256','DL=257..65535','DL no registrado']:
    print(f'{k}: {bins[k]}')
if fails:
    print('===== CORRIDAS SIN APROBAR (NO SE DESCARTAN) =====')
    for seed,rc,err,dl in fails:
        print(f'seed={seed} exit={rc} UVM_ERROR={err} DL={dl}')
PY
fi
exit "$result"
