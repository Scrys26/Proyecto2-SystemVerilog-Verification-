# -----------------------------------------------------------------------------
# Makefile mínimo para compilar y correr con Synopsys VCS + UVM 1.2
#
#   make                       compila y corre uart_hello_test con semilla 1
#   make run TEST=x SEED=42    corre otra prueba o semilla (sin recompilar)
#   make run ARGS="-f tests/caso.args"
#   make run VERB=300          corre con más detalle (0, 100, 200, 300)
#   make BUS8=1                compila la variante de bus de 8 bits
#   make cov                   fusiona la cobertura y genera el reporte HTML
#   make verdi                 abre Verdi con la base de datos de compilación
# -----------------------------------------------------------------------------

TEST  ?= uart_hello_test
SEED  ?= 1
ARGS  ?=
BUS8  ?= 0
FSDB  ?= 0
# Verbosidad numérica de UVM: 0 veredicto, 100 comprobaciones, 200 pasos, 300 detalle de cada acceso.
VERB  ?= 100

DEFINES :=
ifeq ($(BUS8),1)
  DEFINES += +define+DATA_BUS_WIDTH_8
endif
ifeq ($(FSDB),1)
  DEFINES += +define+DUMP_FSDB
endif

COV_TYPES := line+cond+fsm+branch+tgl

VCS_OPTS := -full64 -sverilog -ntb_opts uvm-1.2 \
            -timescale=1ns/1ps \
            -debug_access+all -kdb \
            -cm $(COV_TYPES) -cm_hier cov_hier.cfg -cm_noconst \
            $(DEFINES) \
            -f tb/filelist.f \
            -top tb_top \
            -l comp.log

# CASE=nombre agrega -f tests/nombre.args y lo pone en el nombre del log y de la base de cobertura.
CASE  ?=
ifneq ($(CASE),)
  ARGS += -f tests/$(CASE).args
endif
RUN_ID := $(TEST)$(if $(CASE),_$(CASE))_$(SEED)

SIMV_OPTS := +UVM_TESTNAME=$(TEST) +ntb_random_seed=$(SEED) \
             -cm $(COV_TYPES) -cm_name $(RUN_ID) \
             +UVM_VERBOSITY=$(VERB) \
             $(ARGS) \
             -l run_$(RUN_ID).log

.PHONY: all comp run casos cov verdi clean

all: comp run

comp: cov_hier.cfg
	vcs $(VCS_OPTS)

run:
	./simv $(SIMV_OPTS)

# Casos de esquina: uart_base_test con cada tests/*.args y SEEDS semillas.
#   make casos SEEDS=10                     todos los casos
#   make casos CASOS="dl_zero loopback_on"  solo algunos
SEEDS ?= 10
CASOS ?= $(basename $(notdir $(wildcard tests/*.args)))

casos:
	@for c in $(CASOS); do \
	  for s in $$(seq 1 $(SEEDS)); do \
	    $(MAKE) --no-print-directory run TEST=uart_base_test CASE=$$c SEED=$$s > /dev/null 2>&1; \
	    printf '%-20s semilla %-3s %s\n' $$c $$s \
	      "$$(grep -hE '^UVM_(ERROR|FATAL) *:' run_uart_base_test_$${c}_$$s.log | tr -s ' ' | tr '\n' ' ')"; \
	  done; \
	done

# Solo el DUT cuenta para la cobertura de código. Las aserciones van con bind dentro de uart_top,
# así que se sacan aparte: son del ambiente, no del diseño.
cov_hier.cfg:
	echo "+tree tb_top.dut" > $@
	echo "-tree tb_top.dut.u_uart_sva" >> $@
	echo "-tree tb_top.dut.u_uart_serie_sva" >> $@
	echo "-tree tb_top.dut.u_uart_modem_sva" >> $@
	echo "-node tb_top.dut.regs.receiver.toc_value" >> $@
	echo "-node tb_top.dut.regs.receiver.brc_value" >> $@
	echo "-node tb_top.dut.regs.receiver.rbit_in" >> $@
	echo "-node tb_top.dut.regs.block_value" >> $@

cov:
	urg -full64 -dir simv.vdb -dbname merged -report cov_report -format both

verdi:
	verdi -dbdir simv.daidir -ssf waves.fsdb &

clean:
	rm -rf simv simv.daidir simv.vdb csrc ucli.key vc_hdrs.h \
	       *.log *.fsdb cov_report merged.vdb cov_hier.cfg \
	       novas* verdiLog AN.DB

include Makefile.runs
