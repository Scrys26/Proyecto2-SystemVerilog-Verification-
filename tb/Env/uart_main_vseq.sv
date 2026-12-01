// Secuencia virtual principal (plan 6.3). Es la única secuencia de uart_base_test:
// cada escenario se elige con knobs (+UART_*), no con pruebas dirigidas (regla E1).
// La revisión de resultados la hacen los scoreboards; aquí solo se genera estímulo.
class uart_main_vseq extends uvm_sequence #(uvm_sequence_item);
  `uvm_object_utils(uart_main_vseq)
  `uvm_declare_p_sequencer(uart_virtual_sequencer)

  virtual wishB_if wb_vif;
  virtual int_if   irq_vif;
  virtual serie_if ser_vif;

  uart_env_cfg       cfg;
  uart_ral_env       ral;
  uart_modem_irq_cov cov;

  int unsigned service_mode;   // 0 polling, 1 interrupciones, 2 mixto
  bit          traffic_done;
  semaphore    bus_guard;      // un solo hilo hace a la vez los accesos de varios pasos

  // Configuración de la corrida
  bit [7:0] lcr;
  bit [7:0] fcr;
  bit [7:0] ier;
  bit [7:0] mcr;

  function new(string name = "uart_main_vseq");
    super.new(name);
    bus_guard = new(1);
  endfunction

  task body();
    get_handles();

    if (!cfg.ser_cfg.randomize())
      `uvm_fatal("MAIN_VSEQ", "No se pudo aleatorizar config_serie")

    pick_service_mode();

    `uvm_info("MAIN_VSEQ", $sformatf(
      "Modo=%0d DL=%0d LCR=%02h TL=%0d",
      service_mode, cfg.ser_cfg.dl,
      cfg.ser_cfg.get_lcr(), cfg.ser_cfg.fifo_trigger), UVM_LOW)

    // Valores de reset por la puerta delantera (V-RST-01)
    hw_reset_check();

    // Secuencias integradas del RAL antes de configurar, sin tráfico (V-REG-03)
    if (cfg.reg_access_en || cfg.reg_bitbash_en)
      builtin_reg_seqs();

    configure_uart(0);

    traffic_done = 0;

    fork
      begin
        fork
          tx_thread();
          rx_thread();
          modem_thread();
          reconfig_thread();
        join

        traffic_done = 1;
      end

      service_thread();
    join

    // Quitamos break para que la línea pueda volver a 1
    if (lcr[6]) begin
      lcr[6] = 0;
      write_reg(ral.regs.LCR, lcr);
    end

    close_uart();

    // Reset a mitad de trama (CE-07, V-RST-02)
    if (cfg.rst_en && chance(cfg.rst_pct))
      reset_phase();

    `uvm_info("MAIN_VSEQ",
      "Terminaron los hilos y el cierre del UART", UVM_LOW)
  endtask

  // ---------------------------------------------------------------- preparación

  task get_handles();
    if (p_sequencer == null || p_sequencer.cfg == null ||
        p_sequencer.ral == null || p_sequencer.wb_sqr == null ||
        p_sequencer.ser_sqr == null || p_sequencer.modem_sqr == null)
      `uvm_fatal("MAIN_VSEQ", "Faltan secuenciadores, cfg o RAL")

    cfg = p_sequencer.cfg;
    ral = p_sequencer.ral;

    if (!uvm_config_db#(virtual wishB_if)::get(p_sequencer, "", "vif", wb_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro wishB_if")

    if (!uvm_config_db#(virtual int_if)::get(p_sequencer, "", "vif", irq_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro int_if")

    if (!uvm_config_db#(virtual serie_if)::get(p_sequencer, "", "vif", ser_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro serie_if")
  endtask

  task pick_service_mode();
    int unsigned choice;

    choice = $urandom_range(cfg.sw_mode_weights.sum() - 1, 0);

    if (choice < cfg.sw_mode_weights[0])
      service_mode = 0;
    else if (choice < cfg.sw_mode_weights[0] + cfg.sw_mode_weights[1])
      service_mode = 1;
    else
      service_mode = 2;

    if (cov != null)
      cov.set_service_mode(service_mode[1:0]);
  endtask

  // LCR, divisor, FCR, IER y MCR con los valores sorteados.
  // force_loopback lo usa la fase de reset para que stx quede en 1.
  task configure_uart(bit force_loopback);
    lcr = cfg.ser_cfg.get_lcr();
    if (force_loopback)
      lcr[6] = 0;
    write_reg(ral.regs.LCR, lcr);

    set_divisor(cfg.ser_cfg.dl);

    fcr = {cfg.ser_cfg.fifo_trigger, 3'b000, 3'b111};
    write_reg(ral.regs.FCR, fcr);

    ier = 8'h00;
    mcr = 8'h00;
    for (int i = 0; i < 4; i++) begin
      ier[i] = chance(cfg.modem_cfg.ier_weights[i]);
      mcr[i] = chance(cfg.modem_cfg.mcr_weights[i]);
    end
    mcr[4] = force_loopback || chance(cfg.modem_cfg.mcr_loopback_pct);

    write_reg(ral.regs.IER, ier);
    write_reg(ral.regs.MCR, mcr);
  endtask

  // DLM antes que DLL; el bus queda bloqueado para que nadie se meta con DLAB en 1
  task set_divisor(bit [15:0] dl);
    uvm_status_e st;

    p_sequencer.wb_sqr.lock(this);
    ral.write_dl(dl, st, this);
    p_sequencer.wb_sqr.unlock(this);

    if (st != UVM_IS_OK)
      `uvm_fatal("MAIN_VSEQ", "No se pudo configurar el divisor")
  endtask

  // ---------------------------------------------------------------- RAL

  task hw_reset_check();
    uvm_reg_hw_reset_seq seq;

    seq = uvm_reg_hw_reset_seq::type_id::create("hw_reset_seq");
    seq.model = ral.regs;
    seq.start(p_sequencer.wb_sqr, this);
  endtask

  // Solo IER y SCR (y DLL/DLM con DLAB en 1) se prueban así. El resto queda fuera (plan 12.2):
  // RBR/THR e IIR/FCR comparten dirección, LSR, MSR e IIR cambian solos o al leerlos,
  // MCR está modelado como solo escritura, DEBUG es solo lectura y LCR cambia el mapa con DLAB.
  task builtin_reg_seqs();
    uvm_reg skip[] = '{ral.regs.RBR, ral.regs.THR, ral.regs.IIR, ral.regs.FCR,
                       ral.regs.LCR, ral.regs.MCR, ral.regs.LSR, ral.regs.MSR,
                       ral.regs.DEBUG1, ral.regs.DEBUG2};
    uvm_reg_access_seq   acc;
    uvm_reg_bit_bash_seq bash;

    foreach (skip[i]) begin
      uvm_resource_db#(bit)::set({"REG::", skip[i].get_full_name()},
                                 "NO_REG_ACCESS_TEST", 1, this);
      uvm_resource_db#(bit)::set({"REG::", skip[i].get_full_name()},
                                 "NO_REG_BIT_BASH_TEST", 1, this);
    end

    if (cfg.reg_access_en) begin
      acc = uvm_reg_access_seq::type_id::create("reg_access_seq");
      acc.model = ral.regs;
      acc.start(p_sequencer.wb_sqr, this);
    end

    if (cfg.reg_bitbash_en) begin
      bash = uvm_reg_bit_bash_seq::type_id::create("reg_bit_bash_seq");
      bash.model = ral.regs;
      bash.start(p_sequencer.wb_sqr, this);

      // DLL y DLM solo se ven con DLAB en 1
      write_reg(ral.regs.LCR, 8'h83);
      bash = uvm_reg_bit_bash_seq::type_id::create("dl_bit_bash_seq");
      bash.model = ral.dl_regs;
      bash.start(p_sequencer.wb_sqr, this);
      write_reg(ral.regs.LCR, 8'h03);
    end
  endtask

  task write_reg(uvm_reg rg, uvm_reg_data_t value);
    uvm_status_e st;

    rg.write(st, value, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_fatal("MAIN_VSEQ", $sformatf("Fallo escritura de %s", rg.get_name()))
  endtask

  task read_reg(uvm_reg rg, output uvm_reg_data_t value);
    uvm_status_e st;

    rg.read(st, value, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_error("MAIN_VSEQ", $sformatf("Fallo lectura de %s", rg.get_name()))
  endtask

  // ---------------------------------------------------------------- hilos de tráfico

  task tx_thread();
    serie_tx_seq seq;

    seq = serie_tx_seq::type_id::create("tx_seq");
    seq.cfg  = cfg.ser_cfg;
    seq.regs = ral.regs;
    seq.start(p_sequencer.wb_sqr);
  endtask

  task rx_thread();
    serie_rx_seq seq;

    seq = serie_rx_seq::type_id::create("rx_seq");
    seq.start(p_sequencer.ser_sqr);
  endtask

  task modem_thread();
    mod_seq seq;

    seq = mod_seq::type_id::create("modem_seq");
    seq.num_steps = $urandom_range(cfg.cfg_txn_max, cfg.cfg_txn_min);
    seq.start(p_sequencer.modem_sqr);
  endtask

  // Accesos de software mientras hay tráfico: lecturas de cualquier registro,
  // DLL/DLM con DLAB en 1 y limpieza de FIFOs por FCR (V-REG-01, V-REG-02, V-FIFO-02)
  task reconfig_thread();
    repeat (cfg.reg_access_count) begin
      wait_cycles(poll_cycles());

      bus_guard.get(1);

      if (chance(cfg.reg_dlab_pct))
        dlab_access();
      else
        reg_access();

      if (chance(cfg.ser_cfg.fcr_clear_pct))
        fifo_clear();

      bus_guard.put(1);
    end
  endtask

  task reg_access();
    uvm_reg_data_t v;
    uvm_reg        rd[$];

    if (chance(50)) begin
      write_reg(ral.regs.SCR, $urandom_range(255, 0));
      return;
    end

    // MCR no está: el RAL lo modela como solo escritura
    rd = '{ral.regs.IER, ral.regs.IIR, ral.regs.LCR,
           ral.regs.LSR, ral.regs.MSR, ral.regs.SCR};
`ifndef DATA_BUS_WIDTH_8
    rd.push_back(ral.regs.DEBUG1);
    rd.push_back(ral.regs.DEBUG2);
`endif
    read_reg(rd[$urandom_range(rd.size() - 1, 0)], v);
  endtask

  task dlab_access();
    uvm_reg_data_t v;

    p_sequencer.wb_sqr.lock(this);

    write_reg(ral.regs.LCR, lcr | 8'h80);
    read_reg(ral.dl_regs.DLL, v);
    read_reg(ral.dl_regs.DLM, v);
    write_reg(ral.regs.SCR, $urandom_range(255, 0));
    write_reg(ral.regs.LCR, lcr);

    p_sequencer.wb_sqr.unlock(this);
  endtask

  // FCR[1] limpia RX, FCR[2] limpia TX; al menos uno de los dos
  task fifo_clear();
    bit [1:0] clr;

    clr = $urandom_range(3, 1);
    write_reg(ral.regs.FCR, {fcr[7:6], 3'b000, clr, 1'b1});
  endtask

  // ---------------------------------------------------------------- servicio del UART

  function int unsigned poll_cycles();
    if (cfg.sw_poll_max < 10000 && chance(cfg.sw_poll_tail_pct))
      return $urandom_range(10000, cfg.sw_poll_max + 1);

    return $urandom_range(cfg.sw_poll_max, 0);
  endfunction

  task service_thread();
    while (!traffic_done) begin
      wait_cycles(poll_cycles() + 1);

      if (traffic_done)
        break;

      if (service_mode == 0)
        service_poll();
      else if (irq_vif.mon_cb.int_o === 1'b1)
        service_irq();
      else if (service_mode == 2)
        service_poll();
    end
  endtask

  task service_poll();
    uvm_reg_data_t v;

    bus_guard.get(1);

    read_reg(ral.regs.LSR, v);
    if (v[0])
      drain_rx();

    read_reg(ral.regs.MSR, v);

    bus_guard.put(1);
  endtask

  task service_irq();
    uvm_reg_data_t iir;
    uvm_reg_data_t v;
    int unsigned   n_chars;

    if (chance(cfg.sw_ignore_pct))
      return;

    // Latencia del software medida en tiempos de carácter
    if (cfg.sw_service_delay_max < 100 && chance(cfg.sw_service_tail_pct))
      n_chars = $urandom_range(100, cfg.sw_service_delay_max + 1);
    else
      n_chars = $urandom_range(cfg.sw_service_delay_max, 0);

    repeat (16 * longint'(cfg.ser_cfg.dl) * 12 * n_chars) @(wb_vif.monitor_cb);

    bus_guard.get(1);

    read_reg(ral.regs.IIR, iir);

    case (iir[3:0])
      4'h6:       read_reg(ral.regs.LSR, v);
      4'h4, 4'hC: drain_rx();
      4'h0:       read_reg(ral.regs.MSR, v);
      default: ;  // 4'h2: leer IIR ya atiende THRE
    endcase

    bus_guard.put(1);
  endtask

  task drain_rx();
    uvm_reg_data_t lsr;
    uvm_reg_data_t v;

    repeat (cfg.sw_drain_max) begin
      read_reg(ral.regs.LSR, lsr);
      if (!lsr[0])
        break;
      read_reg(ral.regs.RBR, v);
    end
  endtask

  // Espera FIFO TX vacía, línea en reposo e int_o atendida
  task close_uart();
    uvm_reg_data_t lsr;
    int unsigned   max_polls;

    if (cfg.ser_cfg.dl == 0) begin
      `uvm_info("MAIN_VSEQ", "DL=0: no se espera trafico serie", UVM_LOW)
      return;
    end

    max_polls = cfg.ser_cfg.tx_payload_abs_max * 12 + 64;

    for (int i = 0; i < max_polls; i++) begin
      read_reg(ral.regs.LSR, lsr);

      if (lsr[0])
        drain_rx();

      if (irq_vif.mon_cb.int_o === 1'b1)
        service_irq();

      if (lsr[6:5] == 2'b11 && ser_vif.mon_cb.stx === 1'b1 &&
          irq_vif.mon_cb.int_o === 1'b0) begin
        `uvm_info("MAIN_VSEQ", "TX vacio y linea en reposo", UVM_LOW)
        return;
      end

      wait_cycles(16 * cfg.ser_cfg.dl);
    end

    `uvm_warning("MAIN_VSEQ", "No se confirmo el cierre dentro del limite")
  endtask

  // ---------------------------------------------------------------- reset (CE-07)

  // Reset en un momento al azar con tramas en loopback: puede caer en reposo, en TX o en RX.
  // En loopback stx queda en 1 y el monitor serie no ve tramas cortadas.
  // Los scoreboards se reinician solos al ver wb_rst_i.
  task reset_phase();
    int unsigned n_bytes;
    int unsigned frame;

    // MSR y DEBUG1 (que lleva MSR) siguen a los pines del módem, que el reset no toca
    uvm_resource_db#(bit)::set({"REG::", ral.regs.MSR.get_full_name()},
                               "NO_REG_HW_RESET_TEST", 1, this);
    uvm_resource_db#(bit)::set({"REG::", ral.regs.DEBUG1.get_full_name()},
                               "NO_REG_HW_RESET_TEST", 1, this);

    repeat (cfg.rst_count) begin
      configure_uart(1);

      if (chance(cfg.rst_pop_pct)) begin
        // Con DL=1 el transmisor pasa por s_pop_byte un ciclo después de escribir THR;
        // el reset cae entre 0 y 3 ciclos después para atrapar ese estado (+UART_RST_POP_PCT)
        set_divisor(1);
        write_reg(ral.regs.THR, $urandom_range(255, 0));
        wait_cycles($urandom_range(3, 0));
        pulse_reset(0);
      end
      else begin
        frame   = 16 * cfg.ser_cfg.dl * 12;
        n_bytes = $urandom_range(cfg.ser_cfg.tx_payload_max, 0);   // 0 = reset en reposo
        repeat (n_bytes)
          write_reg(ral.regs.THR, $urandom_range(255, 0));
        wait_cycles($urandom_range(n_bytes * frame, 0));
        pulse_reset();
      end

      hw_reset_check();
    end

    // Después del reset el UART tiene que seguir funcionando
    configure_uart(1);
    repeat ($urandom_range(cfg.ser_cfg.tx_payload_max, 1))
      write_reg(ral.regs.THR, $urandom_range(255, 0));
    close_uart();
    drain_rx();

    mcr[4] = 0;
    write_reg(ral.regs.MCR, mcr);
  endtask

  task pulse_reset(bit sync = 1);
    if (sync)
      @(wb_vif.monitor_cb);
    wb_vif.rst = 1'b1;
    ral.reset_model();
    wait_cycles($urandom_range(4, 1));
    wb_vif.rst = 1'b0;
    wait_cycles(3);
    `uvm_info("MAIN_VSEQ", "Reset aplicado", UVM_MEDIUM)
  endtask

  // ---------------------------------------------------------------- utilidades

  function bit chance(int unsigned pct);
    return $urandom_range(99, 0) < pct;
  endfunction

  task wait_cycles(longint unsigned n);
    repeat (n) @(wb_vif.monitor_cb);
  endtask

endclass : uart_main_vseq
