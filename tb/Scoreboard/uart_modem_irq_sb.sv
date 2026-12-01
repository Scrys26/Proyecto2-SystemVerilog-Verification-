
`uvm_analysis_imp_decl(_modem)
`uvm_analysis_imp_decl(_wb_modem)
`uvm_analysis_imp_decl(_irq)

class uart_modem_irq_sb extends uvm_scoreboard;
  `uvm_component_utils(uart_modem_irq_sb)

  uvm_analysis_imp_modem #(mod_pin_event, uart_modem_irq_sb) modem_in;
  uvm_analysis_imp_wb_modem #(wishB_item, uart_modem_irq_sb) wb_in;
  uvm_analysis_imp_irq #(bit, uart_modem_irq_sb) irq_in;

  virtual wishB_if wb_vif;
  virtual mod_if   mod_vif;
  virtual int_if   int_vif;

  uart_msr_model msr_model;
  uart_int_model irq_model;
  uart_modem_irq_cov cov;


  // El ambiente asigna esta referencia; no creamos un segundo modelo.
  uart_serie_model serie_model;


  // Solo hacemos comparaciones completas si llega esa fuente real.
  bit timeout_source_valid;

  // El modo nuevo es opcional hasta validarlo en Red Hat.
  // Por defecto se conserva el predictor de modem que ya paso MSI.
  uart_env_cfg env_cfg;
  bit irq_pred_cont;
  bit irq_recover_prev;
  bit full_sources_stable;
  bit [15:0] dl_shadow;
  realtime last_clk_time;
  realtime clk_period;
  realtime last_thr_write_time;
  realtime last_bus_access_time;
  int unsigned full_iir_checks;
  int unsigned full_int_checks;
  int unsigned full_iir_skips;

  // Cada bit indica una posible causa de omision de IIR.
  // Se guarda al detectar la lectura, no cuando llega su ACK.
  localparam bit [8:0] SKIP_NO_CLOCK = 9'h001;
  localparam bit [8:0] SKIP_BUS = 9'h002;
  localparam bit [8:0] SKIP_RX_EDGE = 9'h004;
  localparam bit [8:0] SKIP_RX_TO = 9'h008;
  localparam bit [8:0] SKIP_THRE = 9'h010;
  localparam bit [8:0] SKIP_RX_ERR = 9'h020;
  localparam bit [8:0] SKIP_SOURCES = 9'h040;
  localparam bit [8:0] SKIP_OTHER      = 9'h080;
  localparam bit [8:0] SKIP_PREV_READY = 9'h100;

  bit [8:0] full_skip_flags;
  int unsigned iir_skip_no_clock;
  int unsigned iir_skip_bus;
  int unsigned iir_skip_rx_edge;
  int unsigned iir_skip_rx_timeout;
  int unsigned iir_skip_thre;
  int unsigned iir_skip_rx_error;
  int unsigned iir_skip_sources;
  int unsigned iir_skip_other;
  int unsigned iir_skip_prev_ready;
  int unsigned iir_shadow_prev_checked;
  int unsigned iir_shadow_prev_match;
  int unsigned iir_shadow_prev_mismatch;
  int unsigned iir_recovered_prev;
  int unsigned iir_skipped_current_unstable;
  int unsigned iir_skipped_prev_only;
  int unsigned wb_decode_fail_reads;
  int unsigned wb_debug_reads;

  bit irq_compare_ready;

  // Ciclos sin comparar int_o/IIR después de escribir IER. Con una interrupción
  // pendiente, el DUT tarda 1-2 ciclos en bajar int_o (ier, *_int_pnd e int_o son
  // registros) y el momento exacto respecto al ack no es fijo. Ver uart_regs.v:807-845.
  localparam int unsigned IER_SETTLE_CYCLES = 4;
  int unsigned ier_settle;
  int unsigned ier_settle_skips;
  bit warned_partial_sources;
  int unsigned iir_modem_checks;
  int unsigned iir_modem_pending_checks;
  int unsigned int_modem_checks;
  int unsigned int_modem_high_checks;

  bit [7:0] lcr_shadow;
  bit [3:0] ier_shadow;
  bit [4:0] mcr_shadow;
  bit [1:0] fcr_tl;

  logic [7:0] next_lsr;
  int unsigned next_rx_count;
  logic next_timeout;

  bit sources_ready;
  bit irq_history_ok;
  bit irq_prediction_valid;
  bit warned_sources;

  bit wb_qualified_prev;
  bit lsr_read_prev;
  bit [1:0] wb_state;
  bit wb_wre;

  bit [`UART_ADDR_WIDTH-1:0] wb_adr_prev;
  bit [`UART_DATA_WIDTH-1:0] wb_dat_prev;
  bit [3:0] wb_sel_prev;
  bit wb_we_prev;

  // Guardamos la lectura esperada hasta recibir el ACK.
  typedef struct packed {
    bit [7:0] addr;
    bit [7:0] expected;
    bit valid;
    bit [3:0] ier_at_read;
    bit [3:0] mcr_out_at_read;
    bit loopback_at_read;
    bit [8:0] skip_flags;
    bit ready_prev_at_read;
    bit stable_at_read;
    bit pred_valid_at_read;
    bit recovered_prev;
  } read_info_t;

  read_info_t read_fifo[$];

  bit msr_valid;
  bit warned_pins;
  bit have_cov;

  bit [3:0] last_cov_pins;
  bit [3:0] last_cov_delta;
  bit last_cov_loopback;

  int unsigned modem_events;
  int unsigned irq_events;
  int unsigned irq_cycles;

  int unsigned msr_reads, msr_checks, msr_errors, msr_skipped;
  int unsigned iir_reads, iir_checks, iir_errors, iir_skipped;
  int unsigned int_checks, int_errors;

  function new(
    string name = "uart_modem_irq_sb",
    uvm_component parent = null
  );
    super.new(name, parent);

    modem_in = new("modem_in", this);
    wb_in = new("wb_in", this);
    irq_in = new("irq_in", this);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);

    msr_model = uart_msr_model::type_id::create("msr_model");
    irq_model = uart_int_model::type_id::create("irq_model");
    cov = uart_modem_irq_cov::type_id::create("cov");
    // Los modos salen de knobs del cfg (+UART_INT_PRED_CONT_EN, +UART_INT_RECOVER_PREV_EN)
    if (!uvm_config_db#(uart_env_cfg)::get(this, "", "uart_env_cfg", env_cfg))
      `uvm_fatal("MODEM_SB", "No se encontro uart_env_cfg")

    irq_pred_cont = env_cfg.int_pred_cont_en;
    if (irq_pred_cont)
      `uvm_info("IRQ_PRED", "Predictor continuo experimental activado", UVM_LOW)

    // Prueba opcional: recuperar solamente IIR inactivo y estable.
    // El modo normal no cambia.
    irq_recover_prev = env_cfg.int_recover_prev_en;
    if (irq_recover_prev)
      `uvm_info("IRQ_RECOVER", "Recuperacion estricta de IIR inactivo activada", UVM_LOW)

    if (!uvm_config_db#(virtual wishB_if)::get(
          this, "", "vif", wb_vif))
      `uvm_fatal("MODEM_SB", "No se encontro wishB_if")

    if (!uvm_config_db#(virtual mod_if)::get(
          this, "", "vif", mod_vif))
      `uvm_fatal("MODEM_SB", "No se encontro mod_if")

    if (!uvm_config_db#(virtual int_if)::get(
          this, "", "vif", int_vif))
      `uvm_fatal("MODEM_SB", "No se encontro int_if")
  endfunction

  function void start_of_simulation_phase(uvm_phase phase);
    super.start_of_simulation_phase(phase);
    if (serie_model == null)
      `uvm_fatal("IRQ_SB", "Falta conectar ser_sb.model desde uart_env")
  endfunction

  // Sin el plusarg mantenemos la comprobacion MSI ya validada.
  // En el modo nuevo comparamos solo fuera de las ventanas de cambio.
  function bit can_check_irq();
    if (ier_shadow[2:0] == 3'b000)
      return 1;
    return timeout_source_valid && full_sources_stable;
  endfunction

  // Cantidad de pulsos de baud del temporizador de RX (4 caracteres).
  // Los valores vienen de la tabla del receptor UART.
  function int unsigned timeout_ticks();
    case (lcr_shadow[3:0])
      4'h0: return 448;
      4'h4: return 480;
      4'h1, 4'h8: return 512;
      4'hC: return 544;
      4'h2, 4'h5, 4'h9: return 576;
      4'h3, 4'h6, 4'hA, 4'hD: return 640;
      4'h7, 4'hB, 4'hE: return 704;
      4'hF: return 768;
    endcase
    return 640;
  endfunction

  // Duracion del bloqueo de THRE despues de escribir un byte.
  function int unsigned thre_block_ticks();
    case (lcr_shadow[3:0])
      4'h0: return 96;
      4'h4: return 104;
      4'h1, 4'h8: return 112;
      4'hC: return 120;
      4'h2, 4'h5, 4'h9: return 128;
      4'h3, 4'h6, 4'hA, 4'hD: return 144;
      4'h7, 4'hB, 4'hE: return 160;
      4'hF: return 176;
    endcase
    return 160;
  endfunction

  // Las fuentes se obtienen del modelo serie y del tiempo del bus.
  // No leemos rf_count, counter_t ni los flags internos del DUT.
  function void predict_timed_sources(
    output bit [7:0] exp_lsr,
    output int unsigned exp_rx_count,
    output bit exp_timeout,
    output bit stable,
    output bit [8:0] skip_flags
  );
    realtime age_rx;
    realtime age_tx;
    realtime timeout_time;
    realtime thre_time;
    realtime margin;

    exp_lsr = serie_model.lsr_expected();
    exp_rx_count = serie_model.rx_level();
    exp_timeout = 0;
    stable = 0;
    skip_flags = 0;

    if (clk_period <= 0.0 || dl_shadow == 0) begin
      skip_flags |= SKIP_NO_CLOCK;
      return;
    end

    age_rx = $realtime - serie_model.last_rx_change;
    age_tx = $realtime - last_thr_write_time;
    timeout_time = timeout_ticks() * (1.0 * dl_shadow) * clk_period;
    thre_time = thre_block_ticks() * (1.0 * dl_shadow) * clk_period;
    margin = 10.0 * clk_period;

    // LSR[5] del modelo serie no incluye el bloqueo temporal del RTL.
    // Solo permitimos THRE cuando ese bloqueo ya termino.
    if (last_thr_write_time != 0.0 && age_tx < thre_time)
      exp_lsr[5] = 0;

    if (exp_rx_count != 0 && age_rx >= timeout_time)
      exp_timeout = 1;

    // No comparamos alrededor de cambios de fuente. El RTL registra
    // las causas y el IIR con varios flancos de diferencia.
    stable = 1;
    if (($realtime - last_bus_access_time) < margin) begin
      stable = 0;
      skip_flags |= SKIP_BUS;
    end
    if (serie_model.last_rx_change != 0.0 && age_rx < margin) begin
      stable = 0;
      skip_flags |= SKIP_RX_EDGE;
    end
    if (exp_rx_count != 0 &&
        age_rx + margin >= timeout_time &&
        age_rx <= timeout_time + margin) begin
      stable = 0;
      skip_flags |= SKIP_RX_TO;
    end
    if (last_thr_write_time != 0.0 &&
        age_tx + margin >= thre_time &&
        age_tx <= thre_time + margin) begin
      stable = 0;
      skip_flags |= SKIP_THRE;
    end

    // Una trama fuera de tolerancia no permite predecir RLS con certeza.
    if (serie_model.err_unknown && ier_shadow[2]) begin
      stable = 0;
      skip_flags |= SKIP_RX_ERR;
    end
  endfunction

  function string skip_reason_text(bit [8:0] flags);
    string desc;
    desc = "";
    if (flags & SKIP_NO_CLOCK) desc = {desc, "reloj/divisor "};
    if (flags & SKIP_BUS)      desc = {desc, "acceso-WB-reciente "};
    if (flags & SKIP_RX_EDGE)  desc = {desc, "cambio-RX-reciente "};
    if (flags & SKIP_RX_TO)    desc = {desc, "limite-timeout-RX "};
    if (flags & SKIP_THRE)     desc = {desc, "limite-THRE "};
    if (flags & SKIP_RX_ERR)   desc = {desc, "error-RX-desconocido "};
    if (flags & SKIP_SOURCES)  desc = {desc, "fuentes-no-listas "};
    if (flags & SKIP_OTHER)    desc = {desc, "otra-causa "};
    if (flags & SKIP_PREV_READY)
      desc = {desc, "estado-anterior-no-listo "};
    return desc;
  endfunction

  // Un mismo acceso puede tener mas de un motivo.
  function void count_iir_skip(bit [8:0] flags);
    if (flags & SKIP_NO_CLOCK) iir_skip_no_clock++;
    if (flags & SKIP_BUS)      iir_skip_bus++;
    if (flags & SKIP_RX_EDGE)  iir_skip_rx_edge++;
    if (flags & SKIP_RX_TO)    iir_skip_rx_timeout++;
    if (flags & SKIP_THRE)     iir_skip_thre++;
    if (flags & SKIP_RX_ERR)   iir_skip_rx_error++;
    if (flags & SKIP_SOURCES)  iir_skip_sources++;
    if (flags & SKIP_OTHER)    iir_skip_other++;
    if (flags & SKIP_PREV_READY) iir_skip_prev_ready++;
  endfunction

  function void reset_models();
    msr_model.reset_model();
    irq_model.reset_model();

    lcr_shadow = 8'h03;
    ier_shadow = 4'h0;
    mcr_shadow = 5'h00;
    fcr_tl = 2'b11;
    dl_shadow = 0;
    last_clk_time = 0.0;
    clk_period = 0.0;
    last_thr_write_time = 0.0;
    last_bus_access_time = 0.0;
    full_sources_stable = 0;
    full_skip_flags = 0;

    cov.reset_tracking();

    sources_ready = 0;
    irq_history_ok = 1;
    irq_prediction_valid = 0;
    warned_sources = 0;
    timeout_source_valid = 0;
    irq_compare_ready = 0;
    ier_settle = 0;
    warned_partial_sources = 0;

    wb_qualified_prev = 0;
    lsr_read_prev = 0;
    wb_state = 0;
    wb_wre = 1;

    wb_adr_prev = '0;
    wb_dat_prev = '0;
    wb_sel_prev = '0;
    wb_we_prev = 0;

    read_fifo.delete();

    msr_valid = 1;
    warned_pins = 0;
    have_cov = 0;
  endfunction

  function int unsigned get_rx_trigger();
    case (fcr_tl)
      2'b00: return 1;
      2'b01: return 4;
      2'b10: return 8;
      2'b11: return 14;
    endcase

    return 14;
  endfunction

  // Diego debe enviar estas fuentes antes de cada ciclo.
  function void provide_irq_sources(
    input logic [7:0] lsr_expected,
    input int unsigned rx_count_expected,
    input logic timeout_expected,
    input bit timeout_valid = 1'b1
  );
    if (sources_ready) begin
      irq_history_ok = 0;
      irq_prediction_valid = 0;

      `uvm_error("IRQ_SB",
        "Fuentes repetidas en el mismo ciclo")
    end

    next_lsr = lsr_expected;
    next_rx_count = rx_count_expected;
    next_timeout = timeout_expected;
    timeout_source_valid = timeout_valid;

    sources_ready = 1;
  endfunction

  // DEBUG1 y DEBUG2 se leen con los 4 bytes del bus habilitados.
  function bit is_debug_read(
    input bit [`UART_ADDR_WIDTH-1:0] bus_addr,
    input bit [3:0] sel
  );
`ifdef DATA_BUS_WIDTH_8
    return 0;
`else
    return sel == 4'b1111 &&
           (int'(bus_addr) == 8 || int'(bus_addr) == 12);
`endif
  endfunction

  // Obtenemos el byte del registro segun el bus.
  function bit decode_byte(
    input bit [`UART_ADDR_WIDTH-1:0] bus_addr,
    input bit [3:0] sel,
    input bit [`UART_DATA_WIDTH-1:0] data,
    output int unsigned reg_addr,
    output bit [7:0] value
  );
    int lane;

    reg_addr = 0;
    value = 0;

`ifdef DATA_BUS_WIDTH_8

    reg_addr = int'(bus_addr);
    value = data[7:0];

`else

    case (sel)
      4'b0001: lane = 0;
      4'b0010: lane = 1;
      4'b0100: lane = 2;
      4'b1000: lane = 3;
      default: return 0;
    endcase

`ifdef LITLE_ENDIAN
    reg_addr = (int'(bus_addr) & ~3) | lane;
`else
    reg_addr = (int'(bus_addr) & ~3) | (3 - lane);
`endif

    value = (data >> (8 * lane)) & 8'hFF;

`endif

    return 1;
  endfunction

  // Actualizamos los registros esperados.
  function void apply_write(
    input int unsigned addr,
    input bit [7:0] value
  );
    case (addr)

      0: if (lcr_shadow[7])
           dl_shadow[7:0] = value;

      1: begin
        if (!lcr_shadow[7]) begin
          ier_shadow = value[3:0];
          irq_model.set_ier(ier_shadow);
          ier_settle = IER_SETTLE_CYCLES;
          // Recalculamos la validez desde el siguiente ciclo.
          irq_compare_ready = 0;

          // Tomamos cobertura con el nuevo valor de IER.
          if (!$isunknown(int_vif.mon_cb.int_o))
            cov.sample_int_o(
              bit'(int_vif.mon_cb.int_o),
              ier_shadow
            );
        end
        else
          dl_shadow[15:8] = value;
      end

      2: begin
        fcr_tl = value[7:6];
      end

      3: begin
        lcr_shadow = value;
      end

      4: begin
        mcr_shadow = value[4:0];
        msr_model.set_mcr(mcr_shadow);
      end

      default: ;

    endcase
  endfunction

  task run_phase(uvm_phase phase);
    bit access_now;
    bit decoded;

    bit read_lsr;
    bit read_iir;
    bit read_rbr;
    bit write_thr;
    bit read_msr;

    int unsigned addr;
    bit [7:0] value;
    bit [3:0] pins;
    bit [3:0] delta;
    bit lb;

    read_info_t rd;

    reset_models();

    forever begin
      @(wb_vif.monitor_cb);

      if (last_clk_time != 0.0)
        clk_period = $realtime - last_clk_time;
      last_clk_time = $realtime;

      if (wb_vif.monitor_cb.rst !== 1'b0) begin
        reset_models();
        continue;
      end

      if (ier_settle != 0)
        ier_settle--;

      // El modo normal conserva las fuentes que ya validamos para MSI.
      // El modo nuevo calcula las fuentes de RX y THRE desde el modelo.
      if (!sources_ready) begin
        if (irq_pred_cont) begin
          bit [7:0] calc_lsr;
          int unsigned calc_rx;
          bit calc_to;
          bit calc_valid;
          bit [8:0] calc_skip_flags;

          predict_timed_sources(calc_lsr, calc_rx, calc_to,
                                calc_valid, calc_skip_flags);
          full_sources_stable = calc_valid;
          full_skip_flags = calc_skip_flags;
          provide_irq_sources(calc_lsr, calc_rx, calc_to, 1'b1);
        end
        else begin
          provide_irq_sources(
            serie_model.lsr_expected(),
            serie_model.rx_level(),
            1'b0,
            1'b0
          );
        end
      end

      // Revisamos int_o con la prediccion registrada previamente.
      // En el modo nuevo omitimos los flancos cercanos a cambios.
      if (ier_settle != 0 && irq_prediction_valid)
        ier_settle_skips++;

      if (irq_prediction_valid && irq_compare_ready && ier_settle == 0 &&
          (!irq_pred_cont || ier_shadow[2:0] == 0 || full_sources_stable)) begin
        int_checks++;
        if (irq_pred_cont && ier_shadow[2:0] != 0)
          full_int_checks++;
        if (ier_shadow == 4'b1000) begin
          int_modem_checks++;
          if (irq_model.predict_int_o())
            int_modem_high_checks++;
        end

        if ($isunknown(int_vif.mon_cb.int_o) ||
            int_vif.mon_cb.int_o !==
              irq_model.predict_int_o()) begin

          int_errors++;

          `uvm_error("INT_SB",
            $sformatf(
              "int_o=%b esperado=%b IER=%b LSR=%02h RX=%0d TO=%b pendientes=%b",
              int_vif.mon_cb.int_o,
              irq_model.predict_int_o(), ier_shadow,
              next_lsr, next_rx_count, next_timeout,
              irq_model.pending_mask()
            ))
        end
      end

      // Leemos los pines del modem.
      if ($isunknown({
          mod_vif.mon_cb.cts,
          mod_vif.mon_cb.dsr,
          mod_vif.mon_cb.ri,
          mod_vif.mon_cb.dcd
        })) begin

        msr_valid = 0;
        irq_history_ok = 0;
        irq_prediction_valid = 0;

        if (!warned_pins) begin
          `uvm_warning("MODEM_SB",
            "Pines con X/Z; revisar desde reset")
          warned_pins = 1;
        end
      end
      else begin
        pins = {
          mod_vif.mon_cb.cts,
          mod_vif.mon_cb.dsr,
          mod_vif.mon_cb.ri,
          mod_vif.mon_cb.dcd
        };

        msr_model.observe_pins(pins);
      end

      // Identificamos el acceso Wishbone.
      access_now = wb_qualified_prev && wb_wre;

      decoded = 0;
      addr = 0;
      value = 0;

      if (access_now) begin
        decoded = decode_byte(
          wb_adr_prev,
          wb_sel_prev,
          wb_dat_prev,
          addr,
          value
        );
      end

      read_lsr =
        access_now && decoded &&
        !wb_we_prev &&
        addr == 5 &&
        !lcr_shadow[7];

      read_iir =
        access_now && decoded &&
        !wb_we_prev &&
        addr == 2 &&
        !lcr_shadow[7];

      read_rbr =
        access_now && decoded &&
        !wb_we_prev &&
        addr == 0 &&
        !lcr_shadow[7];

      write_thr =
        access_now && decoded &&
        wb_we_prev &&
        addr == 0 &&
        !lcr_shadow[7];

      read_msr =
        access_now && decoded &&
        !wb_we_prev &&
        addr == 6 &&
        !lcr_shadow[7];

      if (read_lsr && lsr_read_prev)
        read_lsr = 0;

      lsr_read_prev =
        access_now && decoded &&
        !wb_we_prev &&
        addr == 5 &&
        !lcr_shadow[7];

      // Guardamos el esperado y la configuracion de la lectura.
      if (access_now && decoded && !wb_we_prev) begin
        rd.addr = addr[7:0];
        rd.expected = 8'h00;
        rd.valid = 0;

        rd.ier_at_read = ier_shadow;
        rd.mcr_out_at_read = mcr_shadow[3:0];
        rd.loopback_at_read = mcr_shadow[4];
        rd.skip_flags = 0;
        rd.ready_prev_at_read = irq_compare_ready;
        rd.stable_at_read = full_sources_stable;
        rd.pred_valid_at_read = irq_prediction_valid;
        rd.recovered_prev = 0;

        if (addr == 2) begin
          rd.expected = irq_model.predict_iir_byte();
          // Comprobamos tanto el estado previo como la estabilidad actual.
          // Asi no aceptamos una lectura durante una nueva transicion.
          rd.valid = irq_prediction_valid && irq_compare_ready &&
                     ier_settle == 0 &&
                     (!irq_pred_cont || ier_shadow[2:0] == 3'b000 ||
                      full_sources_stable);
          if (!rd.valid) begin
            if (!irq_prediction_valid || !irq_history_ok || !sources_ready)
              rd.skip_flags |= SKIP_SOURCES;
            if (!timeout_source_valid && ier_shadow[2:0] != 0)
              rd.skip_flags |= SKIP_SOURCES;
            if (irq_pred_cont && ier_shadow[2:0] != 0)
              rd.skip_flags |= full_skip_flags;
            // A veces el ciclo actual ya esta estable, pero el estado
            // de comparacion se invalido en el ciclo anterior.
            if (!irq_compare_ready && irq_prediction_valid)
              rd.skip_flags |= SKIP_PREV_READY;
            if (rd.skip_flags == 0)
              rd.skip_flags |= SKIP_OTHER;

            // No usamos el valor leido del DUT para decidir si comparar.
            // Solo aceptamos una omision de estado anterior cuando las
            // fuentes actuales son estables y el modelo predice IIR=C1.
            // WB, timeout, THRE y otras exclusiones siguen activas.
            if (irq_recover_prev &&
                ier_settle == 0 &&
                rd.skip_flags == SKIP_PREV_READY &&
                rd.ready_prev_at_read == 1'b0 &&
                rd.pred_valid_at_read &&
                rd.stable_at_read &&
                rd.expected == 8'hC1) begin
              rd.valid = 1;
              rd.recovered_prev = 1;
              rd.skip_flags = 0;
            end
          end
        end

        if (addr == 6) begin
          rd.expected = msr_model.predict_msr();
          rd.valid = msr_valid;
        end

        read_fifo.push_back(rd);
      end

      // Actualizamos las causas de interrupcion.
      // Registramos las operaciones para calcular fuentes temporales.
      if (access_now && decoded) begin
        last_bus_access_time = $realtime;
        if (write_thr)
          last_thr_write_time = $realtime;
      end

      if (irq_history_ok &&
          sources_ready &&
          msr_valid &&
          !$isunknown({next_lsr, next_timeout})) begin

        irq_model.update_sources(
          next_lsr,
          next_rx_count,
          get_rx_trigger(),
          next_timeout,
          msr_model.expected_delta()
        );

        irq_model.tick(
          read_lsr,
          read_iir,
          read_rbr,
          write_thr,
          read_msr
        );

        irq_cycles++;
        irq_prediction_valid = 1;
        irq_compare_ready = can_check_irq();

        if (!irq_compare_ready && !warned_partial_sources && !irq_pred_cont) begin
          `uvm_warning("IRQ_SB",
            "Timeout/THRE/RLS aun sin fuentes exactas; solo se comparara IRQ de modem")
          warned_partial_sources = 1;
        end
      end
      else begin
        irq_history_ok = 0;
        irq_prediction_valid = 0;
        irq_compare_ready = 0;

        if (!warned_sources) begin
          `uvm_warning("IRQ_SB",
            "Sin fuentes por ciclo; IIR e int_o quedan sin comprobar")
          warned_sources = 1;
        end
      end

      sources_ready = 0;
      timeout_source_valid = 0;

      // MSR sigue funcionando aunque falte el modelo serie.
      if (msr_valid)
        msr_model.tick(read_msr);

      if (access_now && decoded && wb_we_prev)
        apply_write(addr, value);

      // Guardamos cobertura cuando cambian los valores.
      if (msr_valid) begin
        delta = msr_model.expected_delta();
        lb = msr_model.in_loopback();

        if (!have_cov ||
            pins != last_cov_pins ||
            delta != last_cov_delta ||
            lb != last_cov_loopback) begin

          cov.sample_modem(pins, delta, lb);

          last_cov_pins = pins;
          last_cov_delta = delta;
          last_cov_loopback = lb;
          have_cov = 1;
        end
      end

      // Seguimos los ciclos del adaptador Wishbone.
      case (wb_state)

        2'd0: begin
          if (wb_qualified_prev) begin
            wb_state = 2'd1;
            wb_wre = 0;
          end
          else begin
            wb_state = 2'd0;
            wb_wre = 1;
          end
        end

        2'd1: begin
          wb_state = 2'd2;
          wb_wre = 0;
        end

        default: begin
          wb_state = 2'd0;
          wb_wre = 0;
        end

      endcase

      wb_qualified_prev =
        wb_vif.monitor_cb.cyc &&
        wb_vif.monitor_cb.stb;

      wb_adr_prev = wb_vif.monitor_cb.adr;
      wb_dat_prev = wb_vif.monitor_cb.dat_m2s;
      wb_sel_prev = wb_vif.monitor_cb.sel;
      wb_we_prev = wb_vif.monitor_cb.we;
    end
  endtask

  // Contamos los eventos que manda el monitor de modem.
  function void write_modem(mod_pin_event t);
    modem_events++;

    if ($isunknown(t.pin_inputs))
      `uvm_warning("MODEM_SB",
        "Evento de modem con X/Z")
  endfunction

  // Revisamos las lecturas que confirma Wishbone.
  function void write_wb_modem(wishB_item t);
    int unsigned addr;
    bit [7:0] value;
    read_info_t rd;

    if (t.we)
      return;

    // Las lecturas DEBUG son de 32 bits; no pertenecen a la cola
    // de lecturas IIR/MSR de 8 bits.
    if (is_debug_read(t.adr, t.sel)) begin
      wb_debug_reads++;
      `uvm_info("MODEM_SB", $sformatf(
        "Lectura DEBUG%0d reconocida: adr=0x%0h sel=0x%0h",
        int'(t.adr) == 8 ? 1 : 2, t.adr, t.sel), UVM_HIGH)
      return;
    end

    if (!decode_byte(
          t.adr,
          t.sel,
          t.dat,
          addr,
          value)) begin

      wb_decode_fail_reads++;
      `uvm_warning("MODEM_SB", $sformatf(
        "Lectura no decodificada: adr=0x%0h sel=0x%0h dat=0x%0h (se espera un solo byte habilitado)",
        t.adr, t.sel, t.dat))
      return;
    end

    if (addr == 2)
      iir_reads++;

    if (addr == 6)
      msr_reads++;

    if (read_fifo.size() == 0) begin
      if (addr == 2)
        iir_skipped++;

      if (addr == 6)
        msr_skipped++;

      `uvm_warning("MODEM_SB",
        "Llego ACK sin lectura esperada")
      return;
    end

    rd = read_fifo.pop_front();

    if (rd.addr != addr[7:0]) begin
      if (addr == 2)
        iir_skipped++;

      if (addr == 6)
        msr_skipped++;

      `uvm_error("MODEM_SB",
        $sformatf(
          "Lectura fuera de orden: esperada=%0d recibida=%0d",
          rd.addr,
          addr
        ))
      return;
    end

    if (addr == 2) begin

      // Esta muestra usa IER del momento de la lectura.
      cov.sample_iir(value[3:0], rd.ier_at_read);

      if (!rd.valid) begin
        iir_skipped++;
        count_iir_skip(rd.skip_flags);
        if (irq_pred_cont && !rd.stable_at_read &&
            rd.ier_at_read[2:0] != 0)
          iir_skipped_current_unstable++;
        if (rd.skip_flags == SKIP_PREV_READY)
          iir_skipped_prev_only++;

        // Solo diagnosticamos las omisiones por estado anterior.
        // No se convierten en checks oficiales ni generan UVM_ERROR.
        if (irq_pred_cont &&
            rd.skip_flags == SKIP_PREV_READY &&
            rd.pred_valid_at_read) begin
          iir_shadow_prev_checked++;
          if (value === rd.expected) begin
            iir_shadow_prev_match++;
            `uvm_info("IRQ_SHADOW", $sformatf(
              "Coincide: IIR=%02h esperado=%02h IER=%b (lectura aun omitida)",
              value, rd.expected, rd.ier_at_read), UVM_LOW)
          end
          else begin
            iir_shadow_prev_mismatch++;
            `uvm_info("IRQ_SHADOW", $sformatf(
              "No coincide: IIR=%02h esperado=%02h IER=%b (no atribuir al DUT)",
              value, rd.expected, rd.ier_at_read), UVM_LOW)
          end
        end

        if (irq_pred_cont && rd.ier_at_read[2:0] != 0)
          full_iir_skips++;
        `uvm_info("IRQ_SKIP", $sformatf(
          "IIR omitido: adr=0x%0h sel=0x%0h IER=%b motivos=%s (flags=%03h) ready_previo=%b estable_actual=%b pred_valido=%b",
          t.adr, t.sel, rd.ier_at_read,
          skip_reason_text(rd.skip_flags), rd.skip_flags,
          rd.ready_prev_at_read, rd.stable_at_read,
          rd.pred_valid_at_read), UVM_LOW)
      end
      else begin
        iir_checks++;
        if (rd.recovered_prev) begin
          iir_recovered_prev++;
          `uvm_info("IRQ_RECOVER", $sformatf(
            "Comparacion IIR inactivo recuperada: leido=%02h esperado=%02h IER=%b",
            value, rd.expected, rd.ier_at_read), UVM_LOW)
        end
        if (irq_pred_cont && rd.ier_at_read[2:0] != 0)
          full_iir_checks++;
        if (rd.ier_at_read == 4'b1000) begin
          iir_modem_checks++;
          if (rd.expected[3:0] == 4'h0)
            iir_modem_pending_checks++;
        end

        if (value !== rd.expected) begin
          iir_errors++;

          `uvm_error("IIR_SB",
            $sformatf(
              "IIR leido=%02h esperado=%02h IER=%b LSR=%02h RX=%0d TO=%b",
              value, rd.expected, rd.ier_at_read,
              next_lsr, next_rx_count, next_timeout
            ))
        end
      end
    end

    if (addr == 6) begin

      // Tomamos cobertura con el MSR leido.
      cov.sample_msr(
        value,
        rd.mcr_out_at_read,
        rd.loopback_at_read
      );

      if (!rd.valid) begin
        msr_skipped++;
      end
      else begin
        msr_checks++;

        if (value !== rd.expected) begin
          msr_errors++;

          `uvm_error("MSR_SB",
            $sformatf(
              "MSR leido=%02h esperado=%02h",
              value,
              rd.expected
            ))
        end
      end
    end
  endfunction

  // El monitor avisa cuando cambia int_o.
  function void write_irq(bit observed);
    irq_events++;

    cov.sample_int_o(observed, ier_shadow);

    `uvm_info("IRQ_SB",
      $sformatf("Cambio int_o=%0b", observed),
      UVM_HIGH)
  endfunction

  function void report_phase(uvm_phase phase);
    super.report_phase(phase);

    `uvm_info("MODEM_IRQ_SB", $sformatf(
      "int_o sin comparar por escritura de IER: %0d ciclos", ier_settle_skips), UVM_LOW)

    `uvm_info("MODEM_IRQ_SB",
      $sformatf(
        "MSR: %0d/%0d checks, errores=%0d, omitidas=%0d | IIR: %0d/%0d checks, errores=%0d, omitidas=%0d | int_o: checks=%0d, errores=%0d | eventos modem=%0d, irq=%0d",
        msr_checks,
        msr_reads,
        msr_errors,
        msr_skipped,
        iir_checks,
        iir_reads,
        iir_errors,
        iir_skipped,
        int_checks,
        int_errors,
        modem_events,
        irq_events
      ),
      UVM_LOW)

    `uvm_info("IRQ_SB", $sformatf(
      "Modo solo modem: IIR checks=%0d IIR modem pendientes=%0d int_o checks=%0d int_o=1 esperados=%0d",
      iir_modem_checks, iir_modem_pending_checks,
      int_modem_checks, int_modem_high_checks
    ), UVM_LOW)

    if (irq_pred_cont)
      `uvm_info("IRQ_PRED", $sformatf(
        "Continuo RX/THRE/RLS: IIR checks=%0d, omitidas=%0d, int_o checks=%0d (solo muestras estables)",
        full_iir_checks, full_iir_skips, full_int_checks
      ), UVM_LOW)

    `uvm_info("IRQ_DIAG", $sformatf(
      "IIR omitidas=%0d: reloj/divisor=%0d, WB=%0d, cambio_RX=%0d, timeout_RX=%0d, THRE=%0d, RX_desconocido=%0d, fuentes=%0d, previo_no_listo=%0d, otras=%0d | DEBUG_32b=%0d, lecturas_WB_invalidas=%0d (una lectura puede tener varios motivos)",
      iir_skipped, iir_skip_no_clock, iir_skip_bus,
      iir_skip_rx_edge, iir_skip_rx_timeout, iir_skip_thre,
      iir_skip_rx_error, iir_skip_sources, iir_skip_prev_ready,
      iir_skip_other, wb_debug_reads, wb_decode_fail_reads
    ), UVM_LOW)

    if (irq_pred_cont)
      `uvm_info("IRQ_SHADOW", $sformatf(
        "Estado anterior solamente: probadas=%0d, coincidencias=%0d, diferencias=%0d (no cuentan como checks oficiales)",
        iir_shadow_prev_checked,
        iir_shadow_prev_match,
        iir_shadow_prev_mismatch
      ), UVM_LOW)

    if (irq_recover_prev)
      `uvm_info("IRQ_RECOVER", $sformatf(
        "Comparaciones inactivas recuperadas=%0d, IIR totales=%0d, omitidas=%0d",
        iir_recovered_prev, iir_checks, iir_skipped
      ), UVM_LOW)

    if (irq_pred_cont)
      `uvm_info("IRQ_FINAL", $sformatf(
        "IIR: checks=%0d, omitidas=%0d, recuperadas=%0d, previo_solo=%0d, inestable_actual=%0d | WB DEBUG=%0d, no_decodificadas=%0d",
        iir_checks, iir_skipped, iir_recovered_prev,
        iir_skipped_prev_only, iir_skipped_current_unstable,
        wb_debug_reads, wb_decode_fail_reads
      ), UVM_LOW)

    if (iir_checks + iir_skipped > iir_reads)
      `uvm_error("IRQ_FINAL", $sformatf(
        "Contadores IIR inconsistentes: checks=%0d omitidas=%0d leidas=%0d",
        iir_checks, iir_skipped, iir_reads))

    if (msr_checks == 0)
      `uvm_warning("MODEM_IRQ_SB",
        "MSR no se comprobo")

    if (iir_checks == 0)
      `uvm_warning("MODEM_IRQ_SB",
        "IIR no se comprobo")

    if (int_checks == 0)
      `uvm_warning("MODEM_IRQ_SB",
        "int_o no se comprobo")
  endfunction

endclass : uart_modem_irq_sb
