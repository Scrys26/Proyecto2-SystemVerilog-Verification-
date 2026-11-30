#!/usr/bin/env bash
set -uo pipefail

# Ejecutar desde la raiz del proyecto, con simv recompilado.
if [[ ! -x ./simv ]]; then
  echo 'ERROR: no existe ./simv. Primero ejecuta make comp con VCS cargado.' >&2
  exit 1
fi

# Mismo escenario que las pruebas individuales aprobadas; ahora con
# predictor continuo y recuperacion conservadora de IIR inactivo.
BASE='+IRQ_PRED_CONT +IRQ_RECOVER_PREV +UART_MCR_LOOPBACK_PCT=0 +UART_TX_BREAK_PCT=0 +UART_DL_ZERO_PCT=0 +UART_DL_MAX_FAST=1 +UART_DL_TAIL_PCT=0 +UART_TX_PAYLOAD_MAX=1 +UART_TX_PAYLOAD_TAIL_PCT=0 +UART_SER_PAYLOAD_MAX=1 +UART_SER_PAYLOAD_TAIL_PCT=0 +UART_REG_ACCESS_COUNT=0 +UART_SW_MODE_WEIGHTS=0,1,0 +UART_SW_IGNORE_PCT=0'

casos=(
  'MSI|1002|0,0,0,100|+UART_MODEM_CHANGE_PCT=50|MODEM_IRQ_SB'
  'THRE|2001|0,100,0,0||THRE_TEST.*FIN:'
  'RDA_CTI|3001|100,0,0,0||CTI_TEST.*FIN:'
  'CTI|4001|100,0,0,0||CTI_TEST.*FIN:'
  'RLS|5001|0,0,100,0||RLS_TEST.*FIN:'
  'PRIO|7001|0,0,0,0|+PRIO_ALL|PRIO_ALL.*FIN: casos=7/7'
  'PRIO|7002|0,0,0,0|+PRIO_ALL|PRIO_ALL.*FIN: casos=7/7'
  'PRIO|7003|0,0,0,0|+PRIO_ALL|PRIO_ALL.*FIN: casos=7/7'
  'PRIO|7004|0,0,0,0|+PRIO_ALL|PRIO_ALL.*FIN: casos=7/7'
)

fallos=0
pasadas=0
for caso in "${casos[@]}"; do
  IFS='|' read -r nombre semilla pesos extra evidencia <<< "$caso"
  log="run_uart_base_test_${semilla}.log"
  terminal="terminal_irq_final_${nombre}_${semilla}.txt"
  echo "===== ${nombre} / ${semilla} ====="

  make run TEST=uart_base_test SEED="$semilla" \
    ARGS="$BASE +UART_IER_WEIGHTS=$pesos $extra" > "$terminal" 2>&1
  codigo=$?

  if [[ ! -f "$log" ]]; then
    echo "FALLO: no se genero $log, consulta $terminal"
    ((fallos+=1))
    continue
  fi

  grep -E '\[IRQ_FINAL\]|\[IRQ_RECOVER\].*recuperadas=|\[MODEM_IRQ_SB\]|\[PRIO_ALL\].*FIN:|UVM_ERROR :|UVM_FATAL :' "$log" || true

  if [[ "$codigo" -ne 0 ]] || \
     ! grep -Eq 'UVM_ERROR[[:space:]]*:[[:space:]]*0([[:space:]]|$)' "$log" || \
     ! grep -Eq 'UVM_FATAL[[:space:]]*:[[:space:]]*0([[:space:]]|$)' "$log" || \
     ! grep -Eq "$evidencia" "$log" || \
     ! grep -q '\[IRQ_FINAL\]' "$log"; then
    echo "FALLO en ${nombre}/${semilla} (retorno=$codigo). Revisa ${log} y ${terminal}."
    ((fallos+=1))
  else
    echo "PASS en ${nombre}/${semilla}"
    ((pasadas+=1))
  fi
  echo
done

echo "RESUMEN: $pasadas/${#casos[@]} simulaciones con evidencia y cero errores UVM; fallos=$fallos"
if [[ "$fallos" -ne 0 ]]; then exit 1; fi
