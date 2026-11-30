
#!/usr/bin/env bash
# Prueba base SIN forzar IER, FCR, LCR ni plusargs especiales.
# Ejecutar desde la raiz del repositorio, con simv ya compilado.
set -uo pipefail

START_SEED="${1:-8001}"
COUNT="${2:-5}"
MAX_SECONDS="${UART_SMOKE_TIMEOUT:-240}"
OUT_DIR="smoke_random_default"

if [[ ! "$START_SEED" =~ ^[0-9]+$ || ! "$COUNT" =~ ^[0-9]+$ || "$COUNT" -eq 0 ]]; then
  echo 'Uso: bash smoke_random_default.sh [primera_semilla] [cantidad]' >&2
  exit 2
fi

if [[ ! -x ./simv ]]; then
  echo 'No existe ./simv. Ejecuta make comp primero.' >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
CSV="$OUT_DIR/resultados.csv"

printf 'semilla,exit_code,uvm_error,uvm_fatal,fin_vseq,modo,dl,lcr,tl,resultado\n' > "$CSV"

fallos=0

for (( i=0; i<COUNT; i++ )); do
  seed=$((START_SEED+i))
  log="run_uart_base_test_${seed}.log"
  stdout="$OUT_DIR/terminal_${seed}.txt"

  echo "===== DEFAULT RANDOM SEMILLA $seed ====="

  # Usa la configuracion aleatoria por defecto.
  if command -v timeout >/dev/null 2>&1; then
    timeout "${MAX_SECONDS}s" make run TEST=uart_base_test SEED="$seed" ARGS="" > "$stdout" 2>&1
    status=$?
  else
    make run TEST=uart_base_test SEED="$seed" ARGS="" > "$stdout" 2>&1
    status=$?
  fi

  errors='ND'
  fatals='ND'
  completed=0
  mode='ND'
  dl='ND'
  lcr='ND'
  tl='ND'

  if [[ -f "$log" ]]; then
    errors=$(grep -E '^UVM_ERROR[[:space:]]*:' "$log" | tail -1 | awk '{print $NF}' || true)
    fatals=$(grep -E '^UVM_FATAL[[:space:]]*:' "$log" | tail -1 | awk '{print $NF}' || true)

    [[ -n "$errors" ]] || errors='ND'
    [[ -n "$fatals" ]] || fatals='ND'

    if grep -q '\[MAIN_VSEQ\].*Terminaron los hilos' "$log"; then
      completed=1
    fi

    summary=$(grep -m1 -E '\[MAIN_VSEQ\] Modo=[0-9]+ DL=[0-9]+ LCR=[[:xdigit:]]+ TL=[0-9]+' "$log" || true)

    if [[ -n "$summary" ]]; then
      mode=$(sed -n 's/.*Modo=\([0-9][0-9]*\).*/\1/p' <<< "$summary")
      dl=$(sed -n 's/.* DL=\([0-9][0-9]*\).*/\1/p' <<< "$summary")
      lcr=$(sed -n 's/.* LCR=\([[:xdigit:]][[:xdigit:]]*\).*/\1/p' <<< "$summary")
      tl=$(sed -n 's/.* TL=\([0-9][0-9]*\).*/\1/p' <<< "$summary")
    fi
  fi

  verdict='FAIL'

  if [[ "$status" -eq 0 && "$errors" == '0' && "$fatals" == '0' && "$completed" -eq 1 && "$mode" != 'ND' ]]; then
    verdict='PASS'
  else
    fallos=$((fallos+1))
  fi

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$seed" "$status" "$errors" "$fatals" "$completed" \
    "$mode" "$dl" "$lcr" "$tl" "$verdict" >> "$CSV"

  echo "$verdict | seed=$seed exit=$status UVM_ERROR=$errors UVM_FATAL=$fatals vseq_fin=$completed modo=$mode DL=$dl LCR=$lcr TL=$tl"

  if [[ "$verdict" == 'FAIL' ]]; then
    echo "  Revisar $stdout y $log"
  fi
done

echo "RESUMEN: $((COUNT-fallos))/$COUNT PASS, fallos=$fallos"
echo "Tabla: $CSV"

if [[ "$fallos" -gt 0 ]]; then
  exit 1
fi
