
set -u -o pipefail

START="${1:-8100}"
COUNT="${2:-200}"
LIMIT="${REG_TIMEOUT:-240}"
EVERY="${REG_CHECKPOINT:-25}"
OUT="${REG_OUT:-regresion_200_bash}"
CSV="$OUT/resultados.csv"
CURVE="$OUT/curva_cobertura.csv"
TEST="${REG_TEST:-uart_base_test}"
# Plusargs extra para todas las semillas, ej. REG_ARGS="-f tests/ep_thre.args"
RUN_ARGS="${REG_ARGS:-}"

if [[ ! "$START" =~ ^[0-9]+$ || ! "$COUNT" =~ ^[0-9]+$ || ! "$LIMIT" =~ ^[0-9]+$ || ! "$EVERY" =~ ^[0-9]+$ ]] || (( COUNT < 1 || LIMIT < 1 || EVERY < 1 )); then
  echo 'Uso: FRESH_COV=1 REG_TIMEOUT=240 bash regresion_200_solo_bash.sh [primera_semilla] [cantidad]' >&2
  exit 2
fi
if [[ ! -f Makefile ]] || ! command -v make >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
  echo 'Ejecutar desde la raiz del proyecto. Se necesitan make y timeout.' >&2
  exit 2
fi
if ! command -v urg >/dev/null 2>&1; then
  echo 'URG no esta disponible en PATH: activa el entorno VCS/URG.' >&2
  exit 2
fi
export LC_ALL=C
mkdir -p "$OUT/logs" "$OUT/checkpoints"

# Solo prepara una base nueva al iniciar. Al reanudar conserva todo lo registrado.
if [[ ! -e "$OUT/.inicializado" ]]; then
  if [[ -e "$CSV" ]]; then
    echo "Existe $CSV pero no $OUT/.inicializado; revisar antes de continuar." >&2
    exit 2
  fi
  if [[ "${FRESH_COV:-0}" != 1 ]]; then
    echo 'Primera ejecucion: usa FRESH_COV=1 para separar la cobertura anterior.' >&2
    exit 2
  fi
  if [[ -d simv.vdb ]]; then
    backup="$OUT/simv_anterior_$(date +%Y%m%d_%H%M%S).vdb"
    echo "Respaldando cobertura antigua en $backup"
    mv simv.vdb "$backup" || exit 2
  fi
  echo 'Compilando baseline de cobertura...'
  if ! make comp > "$OUT/compilacion.log" 2>&1; then
    echo "Error de compilacion. Ver $OUT/compilacion.log" >&2
    exit 2
  fi
  if [[ ! -x ./simv || ! -d simv.vdb ]]; then
    echo 'No aparece ./simv o simv.vdb despues de compilar.' >&2
    exit 2
  fi
  printf 'semilla,exit_code,uvm_error,uvm_fatal,vseq_fin,modo,dl,lcr,tl,resultado,segundos\n' > "$CSV"
  printf 'semillas,pass,fallos,line,cond,branch,fsm,toggle,group,reporte_html\n' > "$CURVE"
  printf 'test=%s\nseed_inicial=%s\ncantidad=%s\nargs=(vacio)\n' "$TEST" "$START" "$COUNT" > "$OUT/configuracion.txt"
  touch "$OUT/.inicializado"
fi
if [[ ! -f "$CSV" || ! -x ./simv || ! -d simv.vdb ]]; then
  echo 'No se puede reanudar: falta CSV, simv o simv.vdb.' >&2
  exit 2
fi

DRY=$(make -n run TEST="$TEST" SEED="$START" ARGS="$RUN_ARGS" 2>&1 || true)
if [[ "$DRY" != *'-cm_name'* || "$DRY" != *'-cm '* ]]; then
  echo 'El Makefile no parece habilitar -cm y -cm_name en make run.' >&2
  echo "$DRY" >&2
  exit 2
fi

# Extrae los valores LINE/COND/BRANCH/FSM/TOGGLE/GROUP cuando el dashboard
# contiene la tabla horizontal habitual de URG. Si cambia el HTML, devuelve ND.
# La fuente autoritativa siempre es el dashboard HTML (no la curva CSV).
extract_metrics() {
  local dashboard="$1"
  if [[ ! -r "$dashboard" ]]; then
    printf 'ND,ND,ND,ND,ND,ND\n'
    return 0
  fi
  awk '
  BEGIN { RS="</tr>"; OFS="," }
  {
    count = split($0, parts, /<t[dh][^>]*>/)
    cells = 0
    for (i=2; i<=count; i++) {
      val=parts[i]
      sub(/<\/[tT][dDhH]>[[:space:][:print:]]*$/, "", val)
      gsub(/<[^>]*>/," ",val)
      gsub(/&nbsp;|&#160;/," ",val)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
      data[++cells]=val
    }
    hits=0
    for (i=1; i<=cells; i++) {
      x=toupper(data[i]); gsub(/[[:space:]]+/,"",x)
      if (x == "LINE" || x == "COND" || x == "BRANCH" || x == "FSM" || x == "TOGGLE" || x == "TGL" || x == "GROUP") {
        slot[x]=i
        hits++
      }
    }
    if (hits >= 5) { have_header=1; next }
    if (have_header) {
      keys[1]="LINE"; keys[2]="COND"; keys[3]="BRANCH"; keys[4]="FSM"; keys[5]="TOGGLE"; keys[6]="GROUP"
      for (j=1;j<=6;j++) {
        key=keys[j]; k=slot[key]
        if (key=="TOGGLE" && !(key in slot)) k=slot["TGL"]
        candidate=(k > 0 && k <= cells) ? data[k] : ""
        if (match(candidate, /[0-9]+([.][0-9]+)?/)) out[j]=substr(candidate,RSTART,RLENGTH)
        else out[j]="ND"
      }
      print out[1],out[2],out[3],out[4],out[5],out[6]
      found=1; exit
    }
  }
  END { if (!found) print "ND,ND,ND,ND,ND,ND" }
  ' "$dashboard"
}

checkpoint() {
  local n="$1" report="$OUT/checkpoints/urg_${1}"
  local merged="$OUT/checkpoints/merged_${1}"
  local urgl="$OUT/checkpoints/urg_${1}.log"
  local vals p f
  echo "===== URG acumulado: ${n} semillas ====="
  if urg -full64 -dir simv.vdb -dbname "$merged" -report "$report" -format both > "$urgl" 2>&1; then
    vals=$(extract_metrics "$report/dashboard.html")
    p=$(awk -F, 'NR>1 && $10=="PASS" {n++} END {print n+0}' "$CSV")
    f=$(awk -F, 'NR>1 && $10!="PASS" {n++} END {print n+0}' "$CSV")
    awk -F, -v n="$n" 'NR == 1 || $1 != n' "$CURVE" > "$CURVE.tmp" || return 1
    mv "$CURVE.tmp" "$CURVE"
    printf '%s,%s,%s,%s,%s\n' "$n" "$p" "$f" "$vals" "$report/dashboard.html" >> "$CURVE"
    echo "Cobertura [LINE,COND,BRANCH,FSM,TOGGLE,GROUP]: $vals"
    echo "Ver reporte: $report/dashboard.html"
    if [[ "$vals" == 'ND,ND,ND,ND,ND,ND' ]]; then
      echo 'URG HTML diferente o falta tabla: revisar dashboard.html y groups.html manualmente.'
    fi
  else
    echo "Aviso: URG no pudo generar $n. Revisar $urgl" >&2
  fi
}

END_SEED=$((START + COUNT - 1))
for ((seed=START; seed<=END_SEED; seed++)); do
  if awk -F, -v id="$seed" 'NR>1 && $1==id {seen=1} END {exit !seen}' "$CSV"; then
    echo "SKIP semilla=$seed (ya registrada)"
    continue
  fi
  logfile="run_${TEST}_${seed}.log"
  stdout="$OUT/logs/terminal_${seed}.txt"
  if [[ -e "$logfile" ]]; then
    mv "$logfile" "$OUT/logs/log_anterior_${seed}_$(date +%s).log" || exit 2
  fi

  echo "===== ALEATORIA $seed / $END_SEED ====="
  begin=$SECONDS
  timeout --signal=TERM --kill-after=10s "${LIMIT}s" \
    make run TEST="$TEST" SEED="$seed" ARGS="$RUN_ARGS" > "$stdout" 2>&1
  rc=$?
  elapsed=$((SECONDS - begin))

  errors=ND; fatals=ND; completed=0; mode=ND; dl=ND; lcr=ND; tl=ND; verdict=FAIL_RUN
  if [[ -f "$logfile" ]]; then
    errors=$(grep -E '^UVM_ERROR[[:space:]]*:' "$logfile" | tail -1 | awk '{print $NF}' || true)
    fatals=$(grep -E '^UVM_FATAL[[:space:]]*:' "$logfile" | tail -1 | awk '{print $NF}' || true)
    [[ -n "$errors" ]] || errors=ND
    [[ -n "$fatals" ]] || fatals=ND
    if grep -q '\[MAIN_VSEQ\].*Terminaron los hilos' "$logfile"; then completed=1; fi
    line=$(grep -m1 -E '\[MAIN_VSEQ\] Modo=[0-9]+ DL=[0-9]+ LCR=[[:xdigit:]]+ TL=[0-9]+' "$logfile" || true)
    if [[ -n "$line" ]]; then
      mode=$(sed -n 's/.*Modo=\([0-9][0-9]*\).*/\1/p' <<< "$line")
      dl=$(sed -n 's/.* DL=\([0-9][0-9]*\).*/\1/p' <<< "$line")
      lcr=$(sed -n 's/.* LCR=\([[:xdigit:]][[:xdigit:]]*\).*/\1/p' <<< "$line")
      tl=$(sed -n 's/.* TL=\([0-9][0-9]*\).*/\1/p' <<< "$line")
    fi
    cp "$logfile" "$OUT/logs/log_${seed}.log" || true
  fi

  if (( rc == 124 || rc == 137 )); then
    verdict=TIMEOUT
  elif (( rc == 0 )) && [[ "$errors" == 0 && "$fatals" == 0 && "$completed" == 1 ]]; then
    verdict=PASS
  elif [[ "$errors" =~ ^[1-9][0-9]*$ ]]; then
    if [[ "$errors" == 1 ]] && grep -Eqi 'RX despu[eé]s de overrun' "$logfile"; then
      verdict=OVERRUN_RTL  # No es PASS; conserva evidencia del fallo.
    else
      verdict=FAIL_UVM
    fi
  fi
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$seed" "$rc" "$errors" "$fatals" "$completed" "$mode" "$dl" "$lcr" "$tl" "$verdict" "$elapsed" >> "$CSV"
  echo "$verdict | semilla=$seed error=$errors fatal=$fatals DL=$dl tiempo_real=${elapsed}s"

  n=$(awk 'END {print NR-1}' "$CSV")
  if (( n % EVERY == 0 || n == COUNT )); then checkpoint "$n"; fi
done

n=$(awk 'END {print NR-1}' "$CSV")
# Si el ultimo checkpoint no pudo generarse o se interrumpio, reintentarlo.
if [[ ! -s "$OUT/checkpoints/urg_${n}/dashboard.html" ]] && (( n > 0 )); then checkpoint "$n"; fi
awk -F, 'NR>1 {total++; x[$10]++} END {
  printf "RESUMEN: %d registradas | PASS=%d | OVERRUN_RTL=%d | FAIL_UVM=%d | TIMEOUT=%d | FAIL_RUN=%d\n", total,x["PASS"],x["OVERRUN_RTL"],x["FAIL_UVM"],x["TIMEOUT"],x["FAIL_RUN"]
}' "$CSV"
echo "Resultados: $CSV"
echo "Curva: $CURVE"
echo "Cobertura URG: $OUT/checkpoints/urg_*/dashboard.html"
if awk -F, 'NR>1 && $10!="PASS" {bad=1} END {exit !bad}' "$CSV"; then
  echo 'Hay semillas con fallos o timeouts: conservar logs y documentarlas.'
  exit 1
fi
