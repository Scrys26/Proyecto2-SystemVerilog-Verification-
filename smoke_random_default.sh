#!/usr/bin/env bash
# Pruebas aleatorias sin plusargs que fuercen una configuración.
set -u
fails=0
for seed in 8001 8002 8003 8004 8005; do
  echo "===== RANDOM BASE SEED $seed ====="
  make run TEST=uart_base_test SEED="$seed" > "terminal_loopbreak_${seed}.txt" 2>&1
  rc=$?
  log="run_uart_base_test_${seed}.log"
  if [[ ! -f "$log" ]]; then
    echo "FAIL: falta el log $log (exit=$rc)"
    fails=$((fails+1))
    continue
  fi
  grep -E 'MAIN_VSEQ.*Modo=|Break en loopback|UVM_ERROR :|UVM_FATAL :' "$log" | tail -n 15 || true
  errors=$(awk '/^UVM_ERROR[[:space:]]*:/ {print $3; exit}' "$log")
  fatals=$(awk '/^UVM_FATAL[[:space:]]*:/ {print $3; exit}' "$log")
  if [[ $rc -eq 0 && "$errors" == 0 && "$fatals" == 0 ]]; then
    echo "PASS: seed=$seed"
  else
    echo "FAIL: seed=$seed exit=$rc UVM_ERROR=${errors:-no-reportado} UVM_FATAL=${fatals:-no-reportado}"
    fails=$((fails+1))
  fi
done
echo "RESUMEN: fallos=$fails de 5"
if [[ $fails -ne 0 ]]; then exit 1; fi
