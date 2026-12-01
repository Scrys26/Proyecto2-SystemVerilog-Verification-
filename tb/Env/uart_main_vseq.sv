
class uart_main_vseq extends uvm_sequence #(uvm_sequence_item);
  `uvm_object_utils(uart_main_vseq)
  `uvm_declare_p_sequencer(uart_virtual_sequencer)

  virtual wishB_if wb_vif;
  virtual int_if irq_vif;
  virtual serie_if ser_vif;

  uart_env_cfg cfg;
  uart_ral_env ral;
  uart_modem_irq_cov cov;

  int unsigned service_mode;
  bit traffic_done;
  semaphore bus_guard;

  int unsigned thre_iir_checks;
  int unsigned thre_irq_checks;
  int unsigned thre_errors;

  int unsigned rda_iir_checks;
  int unsigned rda_irq_checks;
  int unsigned rda_lsr_checks;
  int unsigned rda_rbr_reads;
  int unsigned rda_errors;

  int unsigned cti_iir_checks;
  int unsigned cti_irq_checks;
  int unsigned cti_lsr_checks;
  int unsigned cti_rbr_reads;
  int unsigned cti_errors;

  int unsigned rls_iir_checks;
  int unsigned rls_irq_checks;
  int unsigned rls_lsr_checks;
  int unsigned rls_rbr_reads;
  int unsigned rls_errors;

  int unsigned prio_iir_checks;
  int unsigned prio_irq_checks;
  int unsigned prio_lsr_checks;
  int unsigned prio_rbr_reads;
  int unsigned prio_errors;

  int unsigned pa_iir_checks;
  int unsigned pa_irq_checks;
  int unsigned pa_lsr_checks;
  int unsigned pa_rbr_reads;
  int unsigned pa_msr_reads;
  int unsigned pa_errors;
  int unsigned pa_cases_ok;

  function new(string name = "uart_main_vseq");
    super.new(name);
    bus_guard = new(1);
  endfunction

  task body();
    uvm_reg_hw_reset_seq reset_seq;
    bit [7:0] lcr;
    bit [7:0] fcr;
    bit [7:0] ier;
    bit [7:0] mcr;
    int unsigned total_weight;
    int unsigned choice;

    if (p_sequencer == null || p_sequencer.cfg == null ||
        p_sequencer.ral == null || p_sequencer.wb_sqr == null ||
        p_sequencer.ser_sqr == null || p_sequencer.modem_sqr == null)
      `uvm_fatal("MAIN_VSEQ", "Faltan secuenciadores, cfg o RAL")

    cfg = p_sequencer.cfg;
    ral = p_sequencer.ral;
    cfg.check_cfg();

    if (!uvm_config_db#(virtual wishB_if)::get(
          p_sequencer, "", "vif", wb_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro wishB_if")

    if (!uvm_config_db#(virtual int_if)::get(
          p_sequencer, "", "vif", irq_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro int_if")

    if (!uvm_config_db#(virtual serie_if)::get(
          p_sequencer, "", "vif", ser_vif))
      `uvm_fatal("MAIN_VSEQ", "No se encontro serie_if")

    // Estas pruebas RAL quedan para otro paso.
    if (cfg.reg_bitbash_en || cfg.reg_access_en)
      `uvm_fatal("MAIN_VSEQ", "Pruebas RAL bitbash/access pendientes")

    if (!cfg.ser_cfg.randomize())
      `uvm_fatal("MAIN_VSEQ", "No se pudo aleatorizar config_serie")

    total_weight = cfg.sw_mode_weights[0] +
                   cfg.sw_mode_weights[1] + cfg.sw_mode_weights[2];

    if (total_weight == 0)
      `uvm_fatal("MAIN_VSEQ", "Los pesos del modo de servicio son cero")

    choice = $urandom_range(total_weight - 1, 0);

    if (choice < cfg.sw_mode_weights[0])
      service_mode = 0;
    else if (choice < cfg.sw_mode_weights[0] + cfg.sw_mode_weights[1])
      service_mode = 1;
    else
      service_mode = 2;

    if (cov != null)
      cov.set_service_mode(service_mode[1:0]);

    `uvm_info("MAIN_VSEQ", $sformatf(
      "Modo=%0d DL=%0d LCR=%02h TL=%0d",
      service_mode, cfg.ser_cfg.dl,
      cfg.ser_cfg.get_lcr(), cfg.ser_cfg.fifo_trigger), UVM_LOW)

    // Revisamos primero los registros despues del reset.
    reset_seq = uvm_reg_hw_reset_seq::type_id::create("reset_seq");
    reset_seq.model = ral.regs;
    reset_seq.start(p_sequencer.wb_sqr, this);

    // Configuramos el UART antes del trafico.
    lcr = cfg.ser_cfg.get_lcr();
    write_reg(ral.regs.LCR, lcr);

    // Escribimos DLM antes de DLL y bloqueamos Wishbone.
    begin
      uvm_status_e st;

      p_sequencer.wb_sqr.lock(this);
      ral.write_dl(cfg.ser_cfg.dl, st, this);
      p_sequencer.wb_sqr.unlock(this);

      if (st != UVM_IS_OK)
        `uvm_fatal("MAIN_VSEQ", "No se pudo configurar el divisor")
    end

    fcr = {cfg.ser_cfg.fifo_trigger, 3'b000, 3'b111};
    write_reg(ral.regs.FCR, fcr);

    ier = 8'h00;
    mcr = 8'h00;

    for (int i = 0; i < 4; i++) begin
      ier[i] = ($urandom_range(99, 0) < cfg.modem_cfg.ier_weights[i]);
      mcr[i] = ($urandom_range(99, 0) < cfg.modem_cfg.mcr_weights[i]);
    end

    mcr[4] = ($urandom_range(99, 0) <
              cfg.modem_cfg.mcr_loopback_pct);

    write_reg(ral.regs.IER, ier);
    write_reg(ral.regs.MCR, mcr);

    // Ejecuta todas las prioridades en una sola corrida opcional (+UART_PRIO_ALL_EN=1).
    // Apagado por defecto: no afecta el comportamiento normal de uart_base_test.
    if (cfg.prio_all_en) begin
      if (mcr[4] || lcr[6])
        `uvm_fatal("PRIO_ALL", "Usar sin loopback MCR ni break TX")
      prio_all_test(fcr, lcr, ier);
      return;
    end

    // Chequeos dirigidos heredados: solo con +UART_DIR_CHECKS_EN=1 (apagados por defecto).
    if (cfg.dir_checks_en) begin
      // Esta prueba dirigida corre antes de iniciar los hilos de trafico.
      // Solo se activa cuando THRE es la unica fuente habilitada.
      if (ier[3:0] == 4'b0010) begin
        if (cfg.ser_cfg.dl == 0 || cfg.ser_cfg.dl > 32 ||
            lcr[6] || mcr[4]) begin
          `uvm_warning("THRE_TEST",
            "THRE dirigido omitido: requiere DL=1..32, sin break y sin loopback")
        end
        else
          thre_directed_test();
      end

      // Probamos RDA antes del trafico concurrente, solo con IER[0].
      if (ier[3:0] == 4'b0001) begin
        if (cfg.ser_cfg.dl == 0 || cfg.ser_cfg.dl > 32 ||
            lcr[6] || mcr[4]) begin
          `uvm_warning("RDA_TEST",
            "RDA dirigido omitido: requiere DL=1..32, sin break y sin loopback")
        end
        else begin
          rda_directed_test(fcr);
          cti_directed_test(fcr);
        end
      end

      // Probamos los errores de recepcion con IER[2] como unica fuente.
      if (ier[3:0] == 4'b0100) begin
        if (cfg.ser_cfg.dl == 0 || cfg.ser_cfg.dl > 32 ||
            lcr[6] || mcr[4]) begin
          `uvm_warning("RLS_TEST",
            "RLS omitido: requiere DL=1..32, sin break TX y sin loopback")
        end
        else
          rls_directed_test(fcr, lcr);
      end

      // Cuando RLS y THRE estan habilitadas, comprobamos su prioridad.
      if (ier[3:0] == 4'b0110) begin
        if (cfg.ser_cfg.dl == 0 || cfg.ser_cfg.dl > 32 ||
            lcr[6] || mcr[4]) begin
          `uvm_warning("PRIO_TEST",
            "Prioridad RLS/THRE omitida: requiere DL=1..32, sin break y sin loopback")
        end
        else
          prio_rls_thre_test(fcr, lcr);
      end
    end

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

    // Quitamos break para que la linea pueda volver a 1.
    if (lcr[6])
      write_reg(ral.regs.LCR, lcr & 8'hBF);

    close_uart();

    `uvm_info("MAIN_VSEQ",
      "Terminaron los hilos y el cierre del UART", UVM_LOW)

    // Fase final aleatoria: reconfiguraciones, loopback, break y reset (uart_post_phase.svh)
    post_phase();
  endtask

  task write_reg(uvm_reg rg, uvm_reg_data_t value);
    uvm_status_e st;

    rg.write(st, value, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_fatal("MAIN_VSEQ",
        $sformatf("Fallo escritura de %s", rg.get_name()))
  endtask

  // Esta prueba no usa LSR[5] del modelo porque su retardo es aproximado.
  // Comprueba la IRQ usando IIR e int_o del DUT, con tiempo de espera acotado.
  task thre_check_iir(string step_name, bit [3:0] expected_id);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.IIR.read(st, value, .parent(this));
    thre_iir_checks++;

    if (st != UVM_IS_OK || value[3:0] !== expected_id) begin
      thre_errors++;
      `uvm_error("THRE_TEST", $sformatf(
        "%s: IIR=%02h, esperado ID=%01h, status=%s",
        step_name, value[7:0], expected_id, st.name()))
    end
    else
      `uvm_info("THRE_TEST", $sformatf(
        "%s: IIR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task thre_check_irq(string step_name, bit expected_level);
    thre_irq_checks++;

    if (irq_vif.mon_cb.int_o !== expected_level) begin
      thre_errors++;
      `uvm_error("THRE_TEST", $sformatf(
        "%s: int_o=%b, esperado=%b",
        step_name, irq_vif.mon_cb.int_o, expected_level))
    end
    else
      `uvm_info("THRE_TEST", $sformatf(
        "%s: int_o=%b correcto", step_name, expected_level), UVM_LOW)
  endtask

  task thre_wait_empty(output bit ready);
    uvm_status_e st;
    uvm_reg_data_t lsr;

    ready = 0;

    // THRE puede tardar aproximadamente un caracter en volver a 1.
    for (int i = 0; i < 25; i++) begin
      repeat (16 * int'(cfg.ser_cfg.dl)) @(wb_vif.monitor_cb);
      ral.regs.LSR.read(st, lsr, .parent(this));

      if (st != UVM_IS_OK) begin
        thre_errors++;
        `uvm_error("THRE_TEST", "Fallo la lectura de LSR")
        return;
      end

      if (lsr[5] === 1'b1) begin
        ready = 1;
        return;
      end
    end

    thre_errors++;
    `uvm_error("THRE_TEST", "THRE no volvio a 1 dentro del limite")
  endtask

  task thre_directed_test();
    bit ready;
    uvm_status_e st;
    uvm_reg_data_t lsr;

    thre_iir_checks = 0;
    thre_irq_checks = 0;
    thre_errors = 0;

    `uvm_info("THRE_TEST", "Inicia prueba dirigida THRE", UVM_LOW)

    // Con IER[1]=1 y THR vacio, THRE debe estar pendiente.
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("THR vacio", 1'b1);
    thre_check_iir("THRE inicial", 4'h2);

    // Leer IIR cuando identifica THRE limpia esa interrupcion.
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("Despues de leer IIR", 1'b0);
    thre_check_iir("THRE reconocido", 4'h1);

    // Un byte escrito en THR mantiene THRE desactivada temporalmente.
    write_reg(ral.regs.THR, 8'h55);
    repeat (8) @(wb_vif.monitor_cb);
    ral.regs.LSR.read(st, lsr, .parent(this));
    if (st != UVM_IS_OK || lsr[5] !== 1'b0) begin
      thre_errors++;
      `uvm_error("THRE_TEST", $sformatf(
        "Tras escribir THR, LSR[5]=%b esperado=0", lsr[5]))
    end
    thre_check_irq("Primer byte en THR", 1'b0);
    thre_check_iir("THR ocupado", 4'h1);

    // Cuando THRE reaparece, comprobamos que int_o suba.
    thre_wait_empty(ready);
    if (!ready)
      return;
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("THRE vuelve a activarse", 1'b1);

    // Esta vez limpiamos THRE escribiendo en THR, sin leer IIR.
    write_reg(ral.regs.THR, 8'hA5);
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("THRE limpiada por escritura THR", 1'b0);
    thre_check_iir("Despues de escribir THR", 4'h1);

    // La nueva transmision debe volver a generar THRE.
    thre_wait_empty(ready);
    if (!ready)
      return;
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("Segunda activacion THRE", 1'b1);
    thre_check_iir("Segunda THRE", 4'h2);
    repeat (8) @(wb_vif.monitor_cb);
    thre_check_irq("Segunda limpieza por IIR", 1'b0);
    thre_check_iir("Sin pendientes al final", 4'h1);

    `uvm_info("THRE_TEST", $sformatf(
      "FIN: IIR checks=%0d, int_o checks=%0d, errores=%0d",
      thre_iir_checks, thre_irq_checks, thre_errors), UVM_LOW)
  endtask

  // El RDA se mantiene activo mientras RX tenga al menos 4 bytes.
  task rda_check_iir(string step_name, bit [7:0] expected_value);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.IIR.read(st, value, .parent(this));
    rda_iir_checks++;

    if (st != UVM_IS_OK || value[7:0] !== expected_value) begin
      rda_errors++;
      `uvm_error("RDA_TEST", $sformatf(
        "%s: IIR=%02h, esperado=%02h, status=%s",
        step_name, value[7:0], expected_value, st.name()))
    end
    else
      `uvm_info("RDA_TEST", $sformatf(
        "%s: IIR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task rda_check_irq(string step_name, bit expected_level);
    rda_irq_checks++;

    if (irq_vif.mon_cb.int_o !== expected_level) begin
      rda_errors++;
      `uvm_error("RDA_TEST", $sformatf(
        "%s: int_o=%b, esperado=%b",
        step_name, irq_vif.mon_cb.int_o, expected_level))
    end
    else
      `uvm_info("RDA_TEST", $sformatf(
        "%s: int_o=%b correcto", step_name, expected_level), UVM_LOW)
  endtask

  task rda_check_lsr(string step_name, bit expected_dr);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.LSR.read(st, value, .parent(this));
    rda_lsr_checks++;

    if (st != UVM_IS_OK || value[0] !== expected_dr) begin
      rda_errors++;
      `uvm_error("RDA_TEST", $sformatf(
        "%s: LSR[0]=%b, esperado=%b, status=%s",
        step_name, value[0], expected_dr, st.name()))
    end
  endtask

  // Usamos la secuencia de Diego con un solo caracter por llamada.
  task rda_send_byte();
    serie_rx_seq seq;

    seq = serie_rx_seq::type_id::create("rda_rx_byte");
    seq.start(p_sequencer.ser_sqr);
  endtask

  task rda_read_byte();
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.RBR.read(st, value, .parent(this));
    rda_rbr_reads++;

    if (st != UVM_IS_OK) begin
      rda_errors++;
      `uvm_error("RDA_TEST", "Fallo al leer RBR")
    end
  endtask

  task rda_directed_test(bit [7:0] original_fcr);
    config_serie s;
    int unsigned old_payload_max;
    int unsigned old_payload_tail;
    int unsigned old_delay_max;
    int unsigned old_delay_tail;
    int unsigned old_parity_err;
    int unsigned old_frame_err;
    int unsigned old_break;
    int unsigned old_glitch;
    int unsigned old_baud_out;
    bit irq_seen;

    s = cfg.ser_cfg;
    rda_iir_checks = 0;
    rda_irq_checks = 0;
    rda_lsr_checks = 0;
    rda_rbr_reads = 0;
    rda_errors = 0;

    `uvm_info("RDA_TEST", "Inicia prueba dirigida RDA con trigger de 4 bytes", UVM_LOW)

    // Guardamos la configuracion para no afectar el trafico normal.
    old_payload_max  = s.ser_payload_max;
    old_payload_tail = s.ser_payload_tail_pct;
    old_delay_max    = s.ser_delay_max;
    old_delay_tail   = s.ser_delay_tail_pct;
    old_parity_err   = s.ser_parity_err_pct;
    old_frame_err    = s.ser_frame_err_pct;
    old_break        = s.ser_break_pct;
    old_glitch       = s.ser_glitch_pct;
    old_baud_out     = s.ser_baud_out_pct;

    s.ser_payload_max      = 1;
    s.ser_payload_tail_pct = 0;
    s.ser_delay_max        = 0;
    s.ser_delay_tail_pct   = 0;
    s.ser_parity_err_pct   = 0;
    s.ser_frame_err_pct    = 0;
    s.ser_break_pct        = 0;
    s.ser_glitch_pct       = 0;
    s.ser_baud_out_pct     = 0;

    // FCR=0x47: FIFO activada, limpiar RX/TX, trigger de 4 bytes.
    write_reg(ral.regs.FCR, 8'h47);
    repeat (12) @(wb_vif.monitor_cb);
    rda_check_lsr("FIFO vacia", 1'b0);
    rda_check_iir("Antes de recibir", 8'hC1);
    rda_check_irq("Antes de recibir", 1'b0);

    // Recibimos tres bytes. Todavia no debe aparecer RDA.
    for (int unsigned i = 0; i < 3; i++) begin
      rda_send_byte();
      repeat (12) @(wb_vif.monitor_cb);
      rda_check_lsr($sformatf("Luego de %0d byte(s)", i + 1), 1'b1);
      rda_check_iir($sformatf("Debajo del trigger: %0d", i + 1), 8'hC1);
      rda_check_irq($sformatf("Debajo del trigger: %0d", i + 1), 1'b0);
    end

    // El cuarto byte alcanza el trigger.
    rda_send_byte();
    irq_seen = 0;
    for (int unsigned i = 0; i < 16 * int'(s.dl) * 12; i++) begin
      @(wb_vif.monitor_cb);
      if (irq_vif.mon_cb.int_o === 1'b1) begin
        irq_seen = 1;
        break;
      end
    end
    if (!irq_seen) begin
      rda_errors++;
      `uvm_error("RDA_TEST", "RDA no se activo al recibir el cuarto byte")
    end

    rda_check_lsr("Cuatro bytes recibidos", 1'b1);
    rda_check_irq("FIFO alcanzo trigger", 1'b1);
    rda_check_iir("RDA pendiente", 8'hC4);

    // Leer IIR NO limpia RDA: la FIFO sigue con 4 bytes.
    repeat (8) @(wb_vif.monitor_cb);
    rda_check_irq("Leer IIR no limpia RDA", 1'b1);
    rda_check_iir("RDA sigue pendiente", 8'hC4);

    // Un RBR reduce la ocupacion de 4 a 3 y limpia RDA.
    rda_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    rda_check_irq("Luego de leer un RBR", 1'b0);
    rda_check_iir("Debajo del trigger", 8'hC1);
    rda_check_lsr("Aun quedan tres bytes", 1'b1);

    // Vaciamos la FIFO. El scoreboard serie verifica los datos.
    repeat (3)
      rda_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    rda_check_lsr("FIFO vacia al final", 1'b0);
    rda_check_irq("Fin del drenaje", 1'b0);
    rda_check_iir("Sin interrupciones al final", 8'hC1);

    // Restauramos los knobs y el trigger original.
    s.ser_payload_max      = old_payload_max;
    s.ser_payload_tail_pct = old_payload_tail;
    s.ser_delay_max        = old_delay_max;
    s.ser_delay_tail_pct   = old_delay_tail;
    s.ser_parity_err_pct   = old_parity_err;
    s.ser_frame_err_pct    = old_frame_err;
    s.ser_break_pct        = old_break;
    s.ser_glitch_pct       = old_glitch;
    s.ser_baud_out_pct     = old_baud_out;
    write_reg(ral.regs.FCR, original_fcr);

    `uvm_info("RDA_TEST", $sformatf(
      "FIN: IIR checks=%0d, int_o checks=%0d, LSR checks=%0d, RBR leidos=%0d, errores=%0d",
      rda_iir_checks, rda_irq_checks, rda_lsr_checks,
      rda_rbr_reads, rda_errors), UVM_LOW)
  endtask


  // CTI sucede si RX tiene datos y pasan cuatro tiempos de caracter sin actividad.
  task cti_check_iir(string step_name, bit [7:0] expected_value);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.IIR.read(st, value, .parent(this));
    cti_iir_checks++;

    if (st != UVM_IS_OK || value[7:0] !== expected_value) begin
      cti_errors++;
      `uvm_error("CTI_TEST", $sformatf(
        "%s: IIR=%02h, esperado=%02h, status=%s",
        step_name, value[7:0], expected_value, st.name()))
    end
    else
      `uvm_info("CTI_TEST", $sformatf(
        "%s: IIR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task cti_check_irq(string step_name, bit expected_level);
    cti_irq_checks++;

    if (irq_vif.mon_cb.int_o !== expected_level) begin
      cti_errors++;
      `uvm_error("CTI_TEST", $sformatf(
        "%s: int_o=%b, esperado=%b",
        step_name, irq_vif.mon_cb.int_o, expected_level))
    end
    else
      `uvm_info("CTI_TEST", $sformatf(
        "%s: int_o=%b correcto", step_name, expected_level), UVM_LOW)
  endtask

  task cti_check_lsr(string step_name, bit expected_dr);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.LSR.read(st, value, .parent(this));
    cti_lsr_checks++;

    if (st != UVM_IS_OK || value[0] !== expected_dr) begin
      cti_errors++;
      `uvm_error("CTI_TEST", $sformatf(
        "%s: LSR[0]=%b, esperado=%b, status=%s",
        step_name, value[0], expected_dr, st.name()))
    end
    else
      `uvm_info("CTI_TEST", $sformatf(
        "%s: LSR[0]=%b correcto", step_name, expected_dr), UVM_LOW)
  endtask

  task cti_read_byte();
    uvm_status_e st;
    uvm_reg_data_t data;

    ral.regs.RBR.read(st, data, .parent(this));
    cti_rbr_reads++;

    if (st != UVM_IS_OK) begin
      cti_errors++;
      `uvm_error("CTI_TEST", "Fallo la lectura de RBR")
    end
  endtask

  // Esperamos un maximo de siete tiempos de caracter, sin leer registros.
  task cti_wait_pending(string step_name);
    bit found;
    int unsigned max_cycles;

    found = 0;
    max_cycles = 7 * 12 * 16 * int'(cfg.ser_cfg.dl);

    for (int unsigned i = 0; i < max_cycles; i++) begin
      @(wb_vif.monitor_cb);
      if (irq_vif.mon_cb.int_o === 1'b1) begin
        found = 1;
        break;
      end
    end

    if (!found) begin
      cti_errors++;
      `uvm_error("CTI_TEST", $sformatf(
        "%s: CTI no aparecio dentro de %0d ciclos",
        step_name, max_cycles))
    end
  endtask

  task cti_directed_test(bit [7:0] original_fcr);
    config_serie s;
    int unsigned old_payload_max;
    int unsigned old_payload_tail;
    int unsigned old_delay_max;
    int unsigned old_delay_tail;
    int unsigned old_parity_err;
    int unsigned old_frame_err;
    int unsigned old_break;
    int unsigned old_glitch;
    int unsigned old_baud_out;

    s = cfg.ser_cfg;
    cti_iir_checks = 0;
    cti_irq_checks = 0;
    cti_lsr_checks = 0;
    cti_rbr_reads = 0;
    cti_errors = 0;

    `uvm_info("CTI_TEST", "Inicia prueba dirigida CTI, trigger de 4 bytes", UVM_LOW)

    // Usamos tramas validas y un caracter por llamada.
    old_payload_max  = s.ser_payload_max;
    old_payload_tail = s.ser_payload_tail_pct;
    old_delay_max    = s.ser_delay_max;
    old_delay_tail   = s.ser_delay_tail_pct;
    old_parity_err   = s.ser_parity_err_pct;
    old_frame_err    = s.ser_frame_err_pct;
    old_break        = s.ser_break_pct;
    old_glitch       = s.ser_glitch_pct;
    old_baud_out     = s.ser_baud_out_pct;

    s.ser_payload_max      = 1;
    s.ser_payload_tail_pct = 0;
    s.ser_delay_max        = 0;
    s.ser_delay_tail_pct   = 0;
    s.ser_parity_err_pct   = 0;
    s.ser_frame_err_pct    = 0;
    s.ser_break_pct        = 0;
    s.ser_glitch_pct       = 0;
    s.ser_baud_out_pct     = 0;

    // RX FIFO limpia, trigger en 4, IER[0] ya esta habilitado.
    write_reg(ral.regs.FCR, 8'h47);
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("FIFO vacia al inicio", 1'b0);
    cti_check_irq("Antes de recibir", 1'b0);
    cti_check_iir("Antes de recibir", 8'hC1);

    // Un byte no alcanza el trigger. Antes de cuatro caracteres no hay CTI.
    rda_send_byte();
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("Un byte en FIFO", 1'b1);
    cti_check_irq("Un byte, sin timeout", 1'b0);
    cti_check_iir("Un byte, sin timeout", 8'hC1);

    repeat (12 * 16 * int'(s.dl)) @(wb_vif.monitor_cb);
    cti_check_irq("Un tiempo de caracter", 1'b0);
    cti_check_iir("Antes de los cuatro caracteres", 8'hC1);

    cti_wait_pending("Primer timeout");
    cti_check_irq("CTI activa con un byte", 1'b1);
    cti_check_iir("CTI pendiente", 8'hCC);

    // A diferencia de THRE, leer IIR no limpia CTI.
    repeat (8) @(wb_vif.monitor_cb);
    cti_check_irq("Leer IIR no limpia CTI", 1'b1);
    cti_check_iir("CTI sigue pendiente", 8'hCC);

    cti_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("FIFO vacia despues de RBR", 1'b0);
    cti_check_irq("RBR limpia CTI", 1'b0);
    cti_check_iir("Sin pendientes despues de RBR", 8'hC1);

    // Ahora recibimos dos bytes, siempre por debajo del trigger.
    rda_send_byte();
    rda_send_byte();
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("Dos bytes en FIFO", 1'b1);
    cti_check_irq("Dos bytes sin timeout", 1'b0);
    cti_check_iir("Dos bytes sin timeout", 8'hC1);

    cti_wait_pending("Timeout con dos bytes");
    cti_check_irq("CTI con dos bytes", 1'b1);
    cti_check_iir("CTI con dos bytes", 8'hCC);

    // Leer un byte limpia la interrupcion, pero aun queda uno en RX.
    cti_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("Queda un byte en FIFO", 1'b1);
    cti_check_irq("RBR limpia CTI con un byte restante", 1'b0);
    cti_check_iir("Timer reiniciado tras RBR", 8'hC1);

    // Si dejamos el ultimo byte sin leer, CTI debe aparecer otra vez.
    cti_wait_pending("Segundo timeout con un byte");
    cti_check_irq("CTI vuelve a activarse", 1'b1);
    cti_check_iir("CTI vuelve a activarse", 8'hCC);

    cti_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    cti_check_lsr("FIFO vacia al final", 1'b0);
    cti_check_irq("Fin del drenaje", 1'b0);
    cti_check_iir("Sin interrupciones al final", 8'hC1);

    // Dejamos la misma configuracion que habia antes de la prueba.
    s.ser_payload_max      = old_payload_max;
    s.ser_payload_tail_pct = old_payload_tail;
    s.ser_delay_max        = old_delay_max;
    s.ser_delay_tail_pct   = old_delay_tail;
    s.ser_parity_err_pct   = old_parity_err;
    s.ser_frame_err_pct    = old_frame_err;
    s.ser_break_pct        = old_break;
    s.ser_glitch_pct       = old_glitch;
    s.ser_baud_out_pct     = old_baud_out;
    write_reg(ral.regs.FCR, original_fcr);

    `uvm_info("CTI_TEST", $sformatf(
      "FIN: IIR checks=%0d, int_o checks=%0d, LSR checks=%0d, RBR leidos=%0d, errores=%0d",
      cti_iir_checks, cti_irq_checks, cti_lsr_checks,
      cti_rbr_reads, cti_errors), UVM_LOW)
  endtask


  // RLS tiene prioridad sobre otras fuentes y se limpia leyendo LSR.
  task rls_check_iir(string step_name, bit [7:0] expected_value);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.IIR.read(st, value, .parent(this));
    rls_iir_checks++;

    if (st != UVM_IS_OK || value[7:0] !== expected_value) begin
      rls_errors++;
      `uvm_error("RLS_TEST", $sformatf(
        "%s: IIR=%02h, esperado=%02h, status=%s",
        step_name, value[7:0], expected_value, st.name()))
    end
    else
      `uvm_info("RLS_TEST", $sformatf(
        "%s: IIR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task rls_check_irq(string step_name, bit expected_level);
    rls_irq_checks++;

    if (irq_vif.mon_cb.int_o !== expected_level) begin
      rls_errors++;
      `uvm_error("RLS_TEST", $sformatf(
        "%s: int_o=%b, esperado=%b",
        step_name, irq_vif.mon_cb.int_o, expected_level))
    end
    else
      `uvm_info("RLS_TEST", $sformatf(
        "%s: int_o=%b correcto", step_name, expected_level), UVM_LOW)
  endtask

  // LSR[4:2] son break, framing y paridad. Leer LSR limpia esos bits.
  task rls_check_lsr_error(string step_name, bit [2:0] expected_errors);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.LSR.read(st, value, .parent(this));
    rls_lsr_checks++;

    if (st != UVM_IS_OK || value[4:2] !== expected_errors ||
        value[0] !== 1'b1 || value[7] !== 1'b1) begin
      rls_errors++;
      `uvm_error("RLS_TEST", $sformatf(
        "%s: LSR=%02h, esperado DR=1 ERR[4:2]=%03b FIFO_ERR=1",
        step_name, value[7:0], expected_errors))
    end
    else
      `uvm_info("RLS_TEST", $sformatf(
        "%s: LSR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task rls_check_fifo_empty(string step_name);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.LSR.read(st, value, .parent(this));
    rls_lsr_checks++;

    if (st != UVM_IS_OK || value[4:0] !== 5'b00000) begin
      rls_errors++;
      `uvm_error("RLS_TEST", $sformatf(
        "%s: LSR=%02h, esperado DR/OE/PE/FE/BI=0",
        step_name, value[7:0]))
    end
  endtask

  task rls_read_byte();
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.RBR.read(st, value, .parent(this));
    rls_rbr_reads++;
    if (st != UVM_IS_OK) begin
      rls_errors++;
      `uvm_error("RLS_TEST", "Fallo la lectura de RBR")
    end
  endtask

  // No leemos LSR mientras esperamos: esa lectura reconoceria RLS.
  task rls_wait_pending(string step_name);
    bit found;

    found = 0;
    for (int unsigned i = 0; i < 7 * 12 * 16 * 8; i++) begin
      @(wb_vif.monitor_cb);
      if (irq_vif.mon_cb.int_o === 1'b1) begin
        found = 1;
        break;
      end
    end

    if (!found) begin
      rls_errors++;
      `uvm_error("RLS_TEST", $sformatf(
        "%s: int_o no subio por RLS dentro del limite", step_name))
    end
  endtask

  // Envia un caracter con un error elegido usando la secuencia de Diego.
  task rls_run_case(string case_name, bit [7:0] test_lcr,
                    serie_err_e error_kind, bit [2:0] expected_lsr_errors);
    config_serie s;
    s = cfg.ser_cfg;

    s.ser_parity_err_pct = (error_kind == SER_PARITY_ERR) ? 100 : 0;
    s.ser_frame_err_pct  = (error_kind == SER_FRAME_ERR) ? 100 : 0;
    s.ser_break_pct      = (error_kind == SER_BREAK) ? 100 : 0;

    // Usamos 8E1 para paridad y 8N1 para trama y break.
    write_reg(ral.regs.LCR, test_lcr);
    write_reg(ral.regs.FCR, 8'h47);
    repeat (16) @(wb_vif.monitor_cb);

    rls_check_irq({case_name, " antes de RX"}, 1'b0);
    rls_check_iir({case_name, " antes de RX"}, 8'hC1);

    rda_send_byte();
    rls_wait_pending(case_name);
    repeat (12) @(wb_vif.monitor_cb);

    rls_check_irq({case_name, " pendiente"}, 1'b1);
    rls_check_iir({case_name, " pendiente"}, 8'hC6);

    // A diferencia de THRE, leer IIR no reconoce RLS.
    repeat (8) @(wb_vif.monitor_cb);
    rls_check_irq({case_name, " IIR no limpia"}, 1'b1);
    rls_check_iir({case_name, " sigue pendiente"}, 8'hC6);

    // La primera lectura de LSR debe mostrar el error y reconocer RLS.
    rls_check_lsr_error(case_name, expected_lsr_errors);
    repeat (12) @(wb_vif.monitor_cb);
    rls_check_irq({case_name, " LSR limpia"}, 1'b0);
    rls_check_iir({case_name, " despues de LSR"}, 8'hC1);

    // El dato aun esta en la FIFO: hay que leer RBR para vaciarla.
    rls_read_byte();
    repeat (12) @(wb_vif.monitor_cb);
    rls_check_fifo_empty({case_name, " FIFO vacia"});
    rls_check_irq({case_name, " fin"}, 1'b0);
    rls_check_iir({case_name, " fin"}, 8'hC1);
  endtask

  task rls_directed_test(bit [7:0] original_fcr, bit [7:0] original_lcr);
    config_serie s;
    int unsigned old_payload_max;
    int unsigned old_payload_tail;
    int unsigned old_delay_max;
    int unsigned old_delay_tail;
    int unsigned old_parity_err;
    int unsigned old_frame_err;
    int unsigned old_break;
    int unsigned old_glitch;
    int unsigned old_baud_out;
    uvm_status_e st;

    s = cfg.ser_cfg;
    rls_iir_checks = 0;
    rls_irq_checks = 0;
    rls_lsr_checks = 0;
    rls_rbr_reads = 0;
    rls_errors = 0;

    `uvm_info("RLS_TEST", "Inicia prueba dirigida RLS: paridad, trama y break", UVM_LOW)

    old_payload_max  = s.ser_payload_max;
    old_payload_tail = s.ser_payload_tail_pct;
    old_delay_max    = s.ser_delay_max;
    old_delay_tail   = s.ser_delay_tail_pct;
    old_parity_err   = s.ser_parity_err_pct;
    old_frame_err    = s.ser_frame_err_pct;
    old_break        = s.ser_break_pct;
    old_glitch       = s.ser_glitch_pct;
    old_baud_out     = s.ser_baud_out_pct;

    s.ser_payload_max      = 1;
    s.ser_payload_tail_pct = 0;
    s.ser_delay_max        = 0;
    s.ser_delay_tail_pct   = 0;
    s.ser_parity_err_pct   = 0;
    s.ser_frame_err_pct    = 0;
    s.ser_break_pct        = 0;
    s.ser_glitch_pct       = 0;
    s.ser_baud_out_pct     = 0;

    // Un divisor un poco mayor evita errores por redondeo del tiempo de bit.
    ral.write_dl(16'd8, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("RLS_TEST", "No se pudo poner DL=8")

    rls_run_case("Paridad", 8'h1B, SER_PARITY_ERR, 3'b001);
    rls_run_case("Trama",   8'h03, SER_FRAME_ERR,  3'b010);
    rls_run_case("Break",   8'h03, SER_BREAK,      3'b100);

    // Restauramos todo antes de ejecutar el trafico habitual.
    s.ser_payload_max      = old_payload_max;
    s.ser_payload_tail_pct = old_payload_tail;
    s.ser_delay_max        = old_delay_max;
    s.ser_delay_tail_pct   = old_delay_tail;
    s.ser_parity_err_pct   = old_parity_err;
    s.ser_frame_err_pct    = old_frame_err;
    s.ser_break_pct        = old_break;
    s.ser_glitch_pct       = old_glitch;
    s.ser_baud_out_pct     = old_baud_out;

    ral.write_dl(cfg.ser_cfg.dl, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("RLS_TEST", "No se pudo restaurar DL")
    write_reg(ral.regs.LCR, original_lcr);
    write_reg(ral.regs.FCR, original_fcr);

    `uvm_info("RLS_TEST", $sformatf(
      "FIN: IIR checks=%0d, int_o checks=%0d, LSR checks=%0d, RBR leidos=%0d, errores=%0d",
      rls_iir_checks, rls_irq_checks, rls_lsr_checks,
      rls_rbr_reads, rls_errors), UVM_LOW)
  endtask

  // Esta prueba observa solo puertos y lecturas del UART.
  // No leemos IIR mientras THRE sea la unica causa pendiente,
  // porque leer IIR en ese momento limpiaria la interrupcion.
  task prio_check_iir(string step_name, bit [7:0] expected_value);
    uvm_status_e st;
    uvm_reg_data_t value;

    ral.regs.IIR.read(st, value, .parent(this));
    prio_iir_checks++;

    if (st != UVM_IS_OK || value[7:0] !== expected_value) begin
      prio_errors++;
      `uvm_error("PRIO_TEST", $sformatf(
        "%s: IIR=%02h, esperado=%02h, status=%s",
        step_name, value[7:0], expected_value, st.name()))
    end
    else
      `uvm_info("PRIO_TEST", $sformatf(
        "%s: IIR=%02h correcto", step_name, value[7:0]), UVM_LOW)
  endtask

  task prio_check_irq(string step_name, bit expected_level);
    prio_irq_checks++;

    if (irq_vif.mon_cb.int_o !== expected_level) begin
      prio_errors++;
      `uvm_error("PRIO_TEST", $sformatf(
        "%s: int_o=%b, esperado=%b",
        step_name, irq_vif.mon_cb.int_o, expected_level))
    end
    else
      `uvm_info("PRIO_TEST", $sformatf(
        "%s: int_o=%b correcto", step_name, expected_level), UVM_LOW)
  endtask

  task prio_rls_thre_test(bit [7:0] original_fcr,
                          bit [7:0] original_lcr);
    config_serie s;
    int unsigned old_payload_max;
    int unsigned old_payload_tail;
    int unsigned old_delay_max;
    int unsigned old_delay_tail;
    int unsigned old_parity_err;
    int unsigned old_frame_err;
    int unsigned old_break;
    int unsigned old_glitch;
    int unsigned old_baud_out;
    uvm_status_e st;
    uvm_reg_data_t lsr;
    uvm_reg_data_t data;

    s = cfg.ser_cfg;
    prio_iir_checks = 0;
    prio_irq_checks = 0;
    prio_lsr_checks = 0;
    prio_rbr_reads = 0;
    prio_errors = 0;

    `uvm_info("PRIO_TEST", "Inicia prioridad RLS sobre THRE", UVM_LOW)

    // Usamos exactamente una trama con error de paridad.
    old_payload_max  = s.ser_payload_max;
    old_payload_tail = s.ser_payload_tail_pct;
    old_delay_max    = s.ser_delay_max;
    old_delay_tail   = s.ser_delay_tail_pct;
    old_parity_err   = s.ser_parity_err_pct;
    old_frame_err    = s.ser_frame_err_pct;
    old_break        = s.ser_break_pct;
    old_glitch       = s.ser_glitch_pct;
    old_baud_out     = s.ser_baud_out_pct;

    s.ser_payload_max      = 1;
    s.ser_payload_tail_pct = 0;
    s.ser_delay_max        = 0;
    s.ser_delay_tail_pct   = 0;
    s.ser_parity_err_pct   = 100;
    s.ser_frame_err_pct    = 0;
    s.ser_break_pct        = 0;
    s.ser_glitch_pct       = 0;
    s.ser_baud_out_pct     = 0;

    // FCR=47 habilita FIFO y usa trigger 4; 8E1 para paridad.
    // DL=8 ya fue utilizado con exito en la prueba RLS individual.
    ral.write_dl(16'd8, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_TEST", "No se pudo configurar DL=8")
    write_reg(ral.regs.LCR, 8'h1B);
    write_reg(ral.regs.FCR, 8'h47);
    repeat (20) @(wb_vif.monitor_cb);

    // THRE debe estar pendiente porque THR sigue vacio.
    // Leer LSR ahora es seguro: todavia no enviamos el error RX.
    ral.regs.LSR.read(st, lsr, .parent(this));
    prio_lsr_checks++;
    if (st != UVM_IS_OK || lsr[5] !== 1'b1 ||
        lsr[4:1] !== 4'b0000) begin
      prio_errors++;
      `uvm_error("PRIO_TEST", $sformatf(
        "Antes de RX: LSR=%02h, esperado THRE=1 y sin errores", lsr[7:0]))
    end
    prio_check_irq("Solo THRE pendiente antes de RX", 1'b1);

    // No leemos IIR aqui: eso reconoceria y limpiaria THRE.
    // La secuencia RX termina cuando el driver envio toda la trama.
    rda_send_byte();
    repeat (20) @(wb_vif.monitor_cb);

    // Ahora RLS y THRE estan pendientes a la vez.
    // La primera lectura de IIR debe reportar RLS, no THRE.
    prio_check_irq("RLS y THRE pendientes", 1'b1);
    prio_check_iir("RLS tiene prioridad sobre THRE", 8'hC6);

    // Leer IIR con RLS no elimina ni RLS ni THRE.
    repeat (8) @(wb_vif.monitor_cb);
    prio_check_iir("Leer IIR no limpia RLS", 8'hC6);

    // Solo ahora leemos LSR y limpiamos la causa RLS.
    ral.regs.LSR.read(st, lsr, .parent(this));
    prio_lsr_checks++;
    if (st != UVM_IS_OK || lsr[2] !== 1'b1 ||
        lsr[0] !== 1'b1 || lsr[7] !== 1'b1) begin
      prio_errors++;
      `uvm_error("PRIO_TEST", $sformatf(
        "LSR=%02h, esperado error de paridad y dato RX", lsr[7:0]))
    end
    else
      `uvm_info("PRIO_TEST", $sformatf(
        "RLS reconocida con LSR=%02h", lsr[7:0]), UVM_LOW)

    repeat (12) @(wb_vif.monitor_cb);
    prio_check_irq("THRE sigue solicitando interrupcion", 1'b1);
    prio_check_iir("Luego de limpiar RLS aparece THRE", 8'hC2);

    // La lectura anterior de IIR con ID THRE reconoce esa causa.
    repeat (12) @(wb_vif.monitor_cb);
    prio_check_irq("IIR limpia THRE", 1'b0);
    prio_check_iir("Sin causas pendientes", 8'hC1);

    // Vaciamos RX para no afectar el trafico normal.
    ral.regs.RBR.read(st, data, .parent(this));
    prio_rbr_reads++;
    if (st != UVM_IS_OK) begin
      prio_errors++;
      `uvm_error("PRIO_TEST", "No se pudo leer RBR")
    end
    repeat (12) @(wb_vif.monitor_cb);
    prio_check_irq("Fin de prueba", 1'b0);
    prio_check_iir("FIFO drenada, sin interrupcion", 8'hC1);

    // Restauramos la configuracion usada por el resto del test.
    s.ser_payload_max      = old_payload_max;
    s.ser_payload_tail_pct = old_payload_tail;
    s.ser_delay_max        = old_delay_max;
    s.ser_delay_tail_pct   = old_delay_tail;
    s.ser_parity_err_pct   = old_parity_err;
    s.ser_frame_err_pct    = old_frame_err;
    s.ser_break_pct        = old_break;
    s.ser_glitch_pct       = old_glitch;
    s.ser_baud_out_pct     = old_baud_out;

    ral.write_dl(cfg.ser_cfg.dl, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_TEST", "No se pudo restaurar DL")
    write_reg(ral.regs.LCR, original_lcr);
    write_reg(ral.regs.FCR, original_fcr);

    `uvm_info("PRIO_TEST", $sformatf(
      "FIN: IIR checks=%0d, int_o checks=%0d, LSR checks=%0d, RBR leidos=%0d, errores=%0d",
      prio_iir_checks, prio_irq_checks, prio_lsr_checks,
      prio_rbr_reads, prio_errors), UVM_LOW)
  endtask


  // La suite usa solo IIR, int_o y lecturas de registros visibles.
  // Cada escenario comienza con la FIFO y las fuentes pendientes limpias.
  task pa_check_iir(string what, bit [7:0] expected);
    uvm_status_e st;
    uvm_reg_data_t value;
    ral.regs.IIR.read(st, value, .parent(this));
    pa_iir_checks++;
    if (st != UVM_IS_OK || value[7:0] !== expected) begin
      pa_errors++;
      `uvm_error("PRIO_ALL", $sformatf(
        "%s: IIR=%02h, esperado=%02h", what, value[7:0], expected))
    end
    else
      `uvm_info("PRIO_ALL", $sformatf(
        "%s: IIR=%02h correcto", what, value[7:0]), UVM_LOW)
  endtask

  task pa_check_irq(string what, bit expected);
    pa_irq_checks++;
    if (irq_vif.mon_cb.int_o !== expected) begin
      pa_errors++;
      `uvm_error("PRIO_ALL", $sformatf(
        "%s: int_o=%b, esperado=%b", what,
        irq_vif.mon_cb.int_o, expected))
    end
  endtask

  task pa_read_lsr(string what, bit check_parity);
    uvm_status_e st;
    uvm_reg_data_t data;
    ral.regs.LSR.read(st, data, .parent(this));
    pa_lsr_checks++;
    if (st != UVM_IS_OK || (check_parity && data[2] !== 1'b1)) begin
      pa_errors++;
      `uvm_error("PRIO_ALL", $sformatf(
        "%s: LSR=%02h, se esperaba error de paridad=%0b",
        what, data[7:0], check_parity))
    end
  endtask

  task pa_read_msr();
    uvm_status_e st;
    uvm_reg_data_t data;
    ral.regs.MSR.read(st, data, .parent(this));
    pa_msr_reads++;
    if (st != UVM_IS_OK || data[3:0] == 4'b0000) begin
      pa_errors++;
      `uvm_error("PRIO_ALL", $sformatf(
        "MSR=%02h, se esperaba algun delta de modem", data[7:0]))
    end
  endtask

  task pa_rbr();
    uvm_status_e st;
    uvm_reg_data_t data;
    ral.regs.RBR.read(st, data, .parent(this));
    pa_rbr_reads++;
    if (st != UVM_IS_OK) begin
      pa_errors++;
      `uvm_error("PRIO_ALL", "Fallo la lectura de RBR")
    end
  endtask

  // Deshabilitamos IRQ antes de limpiar FIFO, LSR y MSR.
  task pa_prepare(bit [3:0] ier_bits);
    uvm_status_e st;
    uvm_reg_data_t data;
    write_reg(ral.regs.IER, 8'h00);
    ral.write_dl(16'd8, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_ALL", "No se pudo fijar DL=8")
    write_reg(ral.regs.FCR, 8'h47);
    write_reg(ral.regs.LCR, 8'h1B);
    ral.regs.LSR.read(st, data, .parent(this));
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_ALL", "No se pudo limpiar LSR")
    ral.regs.MSR.read(st, data, .parent(this));
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_ALL", "No se pudo limpiar MSR")
    repeat (20) @(wb_vif.monitor_cb);
    write_reg(ral.regs.IER, {4'b0000, ier_bits});
    repeat (20) @(wb_vif.monitor_cb);
  endtask

  // Una trama por llamada; cambiamos solo la probabilidad de error.
  task pa_send_rx(bit parity_error);
    cfg.ser_cfg.ser_parity_err_pct = parity_error ? 100 : 0;
    rda_send_byte();
    cfg.ser_cfg.ser_parity_err_pct = 0;
  endtask

  task pa_send_four(bit first_bad);
    pa_send_rx(first_bad);
    repeat (8) @(wb_vif.monitor_cb);
    repeat (3) begin
      pa_send_rx(1'b0);
      repeat (8) @(wb_vif.monitor_cb);
    end
  endtask

  // Dos cambios dejan los pines como estaban y generan deltas MSR.
  task pa_modem_change();
    mod_seq seq;
    seq = mod_seq::type_id::create("prio_modem_seq");
    seq.num_steps = 2;
    seq.start(p_sequencer.modem_sqr);
    repeat (24) @(wb_vif.monitor_cb);
  endtask

  // El timeout es de cuatro caracteres; siete dejan margen de sobra.
  task pa_wait_timeout();
    repeat (7 * 12 * 16 * 8) @(wb_vif.monitor_cb);
  endtask

  function void pa_case_done(string label_name, int unsigned errors_before);
    if (pa_errors == errors_before) begin
      pa_cases_ok++;
      `uvm_info("PRIO_ALL", {"PASS: ", label_name}, UVM_LOW)
    end
    else
      `uvm_error("PRIO_ALL", {"FAIL: ", label_name})
  endfunction

  task prio_all_test(bit [7:0] original_fcr,
                     bit [7:0] original_lcr,
                     bit [7:0] original_ier);
    config_serie s;
    int unsigned old_payload_max, old_payload_tail;
    int unsigned old_delay_max, old_delay_tail;
    int unsigned old_parity_err, old_frame_err;
    int unsigned old_break, old_glitch, old_baud_out;
    int unsigned old_modem_pct, old_modem_delay;
    int unsigned errors_before;
    uvm_status_e st;
    uvm_reg_data_t value;

    s = cfg.ser_cfg;
    old_payload_max = s.ser_payload_max;
    old_payload_tail = s.ser_payload_tail_pct;
    old_delay_max = s.ser_delay_max;
    old_delay_tail = s.ser_delay_tail_pct;
    old_parity_err = s.ser_parity_err_pct;
    old_frame_err = s.ser_frame_err_pct;
    old_break = s.ser_break_pct;
    old_glitch = s.ser_glitch_pct;
    old_baud_out = s.ser_baud_out_pct;
    old_modem_pct = cfg.modem_cfg.modem_change_pct;
    old_modem_delay = cfg.modem_cfg.modem_delay_max;

    s.ser_payload_max = 1;
    s.ser_payload_tail_pct = 0;
    s.ser_delay_max = 0;
    s.ser_delay_tail_pct = 0;
    s.ser_parity_err_pct = 0;
    s.ser_frame_err_pct = 0;
    s.ser_break_pct = 0;
    s.ser_glitch_pct = 0;
    s.ser_baud_out_pct = 0;
    cfg.modem_cfg.modem_change_pct = 100;
    cfg.modem_cfg.modem_delay_max = 0;

    pa_iir_checks = 0;
    pa_irq_checks = 0;
    pa_lsr_checks = 0;
    pa_rbr_reads = 0;
    pa_msr_reads = 0;
    pa_errors = 0;
    pa_cases_ok = 0;
    `uvm_info("PRIO_ALL", "Iniciando 7 pruebas de prioridad", UVM_LOW)

    // Usamos DL=8 para que las tramas con errores sean estables.
    ral.write_dl(16'd8, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_ALL", "No se pudo configurar DL=8")
    write_reg(ral.regs.LCR, 8'h1B);

    // 1. RLS > THRE, reutilizando la prueba dirigida ya aprobada.
    write_reg(ral.regs.IER, 8'h06);
    prio_rls_thre_test(original_fcr, original_lcr);
    pa_iir_checks += prio_iir_checks;
    pa_irq_checks += prio_irq_checks;
    pa_lsr_checks += prio_lsr_checks;
    pa_rbr_reads += prio_rbr_reads;
    pa_errors += prio_errors;
    if (prio_errors == 0) begin
      pa_cases_ok++;
      `uvm_info("PRIO_ALL", "PASS: RLS > THRE", UVM_LOW)
    end

    // 2. RLS > RDA.
    errors_before = pa_errors;
    pa_prepare(4'h5);
    pa_send_four(1'b1);
    pa_check_irq("RLS/RDA ambas pendientes", 1'b1);
    pa_check_iir("RLS > RDA", 8'hC6);
    pa_read_lsr("Reconocer RLS", 1'b1);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Despues de RLS queda RDA", 8'hC4);
    pa_rbr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_irq("RDA limpia bajo trigger", 1'b0);
    pa_check_iir("Sin RDA", 8'hC1);
    repeat (3) pa_rbr();
    pa_case_done("RLS > RDA", errors_before);

    // 3. RDA > THRE.
    errors_before = pa_errors;
    pa_prepare(4'h3);
    pa_send_four(1'b0);
    pa_check_iir("RDA > THRE", 8'hC4);
    pa_rbr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_irq("THRE sigue activa", 1'b1);
    pa_check_iir("Queda THRE", 8'hC2);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("THRE reconocida", 8'hC1);
    repeat (3) pa_rbr();
    pa_check_irq("RDA/THRE atendidas", 1'b0);
    pa_case_done("RDA > THRE", errors_before);

    // 4. THRE > MSI.
    errors_before = pa_errors;
    pa_prepare(4'hA);
    pa_modem_change();
    pa_check_iir("THRE > MSI", 8'hC2);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Queda MSI", 8'hC0);
    pa_read_msr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_irq("MSI atendida", 1'b0);
    pa_check_iir("Sin THRE/MSI", 8'hC1);
    pa_case_done("THRE > MSI", errors_before);

    // 5. RLS > CTI, con FIFO por debajo del trigger.
    errors_before = pa_errors;
    pa_prepare(4'h5);
    pa_send_rx(1'b1);
    pa_wait_timeout();
    pa_check_iir("RLS > CTI", 8'hC6);
    pa_read_lsr("Reconocer RLS, queda timeout", 1'b1);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Queda CTI", 8'hCC);
    pa_rbr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_irq("CTI limpia", 1'b0);
    pa_check_iir("Sin RLS/CTI", 8'hC1);
    pa_case_done("RLS > CTI", errors_before);

    // 6. CTI > THRE.
    errors_before = pa_errors;
    pa_prepare(4'h3);
    pa_send_rx(1'b0);
    pa_wait_timeout();
    pa_check_iir("CTI > THRE", 8'hCC);
    pa_rbr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Queda THRE luego de CTI", 8'hC2);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("THRE reconocida", 8'hC1);
    pa_check_irq("Sin CTI/THRE", 1'b0);
    pa_case_done("CTI > THRE", errors_before);

    // 7. Cuatro causas al mismo tiempo: RLS > RDA > THRE > MSI.
    errors_before = pa_errors;
    pa_prepare(4'hF);
    pa_modem_change();
    pa_send_four(1'b1);
    pa_check_iir("Todas: primero RLS", 8'hC6);
    pa_read_lsr("Todas: limpiar RLS", 1'b1);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Todas: luego RDA", 8'hC4);
    pa_rbr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Todas: luego THRE", 8'hC2);
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Todas: finalmente MSI", 8'hC0);
    pa_read_msr();
    repeat (12) @(wb_vif.monitor_cb);
    pa_check_iir("Todas: atendidas", 8'hC1);
    repeat (3) pa_rbr();
    pa_check_irq("Todas: int_o apagada", 1'b0);
    pa_case_done("RLS > RDA > THRE > MSI", errors_before);

    // Dejamos las interfaces y la configuracion como estaban.
    write_reg(ral.regs.IER, 8'h00);
    write_reg(ral.regs.FCR, 8'h47);
    ral.regs.LSR.read(st, value, .parent(this));
    ral.regs.MSR.read(st, value, .parent(this));
    ral.write_dl(cfg.ser_cfg.dl, st, this);
    if (st != UVM_IS_OK)
      `uvm_fatal("PRIO_ALL", "No se pudo restaurar el divisor")
    write_reg(ral.regs.LCR, original_lcr);
    write_reg(ral.regs.FCR, original_fcr);
    write_reg(ral.regs.IER, original_ier);

    s.ser_payload_max = old_payload_max;
    s.ser_payload_tail_pct = old_payload_tail;
    s.ser_delay_max = old_delay_max;
    s.ser_delay_tail_pct = old_delay_tail;
    s.ser_parity_err_pct = old_parity_err;
    s.ser_frame_err_pct = old_frame_err;
    s.ser_break_pct = old_break;
    s.ser_glitch_pct = old_glitch;
    s.ser_baud_out_pct = old_baud_out;
    cfg.modem_cfg.modem_change_pct = old_modem_pct;
    cfg.modem_cfg.modem_delay_max = old_modem_delay;

    `uvm_info("PRIO_ALL", $sformatf(
      "FIN: casos=%0d/7, IIR checks=%0d, int_o checks=%0d, LSR checks=%0d, RBR=%0d, MSR=%0d, errores=%0d",
      pa_cases_ok, pa_iir_checks, pa_irq_checks, pa_lsr_checks,
      pa_rbr_reads, pa_msr_reads, pa_errors), UVM_LOW)
    if (pa_cases_ok != 7 || pa_errors != 0)
      `uvm_error("PRIO_ALL", "La suite de prioridades no paso completa")
  endtask

  task tx_thread();
    serie_tx_seq seq;

    seq = serie_tx_seq::type_id::create("tx_seq");
    seq.cfg = cfg.ser_cfg;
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
    seq.num_steps = cfg.modem_steps;

    seq.start(p_sequencer.modem_sqr);
  endtask

  task reconfig_thread();
    bit [7:0] data;
    int unsigned total;
    int unsigned pick;
    int unsigned op;

    repeat (cfg.reg_access_count) begin
      data = $urandom_range(255, 0);

      // Operación sorteada con UART_REG_OP_WEIGHTS: SCR, lectura, debug, fuera de mapa
      total = cfg.reg_op_weights.sum();
      pick = $urandom_range(total - 1, 0);
      op = 0;
      while (pick >= cfg.reg_op_weights[op]) begin
        pick -= cfg.reg_op_weights[op];
        op++;
      end

      bus_guard.get(1);

      if ($urandom_range(99, 0) < cfg.reg_dlab_pct) begin
        // Bloqueamos el bus mientras cambiamos DLAB.
        p_sequencer.wb_sqr.lock(this);

        write_reg(ral.regs.LCR, cfg.ser_cfg.get_lcr() | 8'h80);
        case (op)
          0: write_reg(ral.regs.SCR, data);
          // Con DLAB=1 las lecturas de 0, 2, 5 y 6 no tienen efectos laterales en el RTL
          1: begin
            bit [7:0] v;
            byte_rd($urandom_range(7, 0), v);
          end
          2: debug_reads();
          default: begin
            bit [7:0] v;
            byte_rd(16 + $urandom_range(7, 0), v);
          end
        endcase
        write_reg(ral.regs.LCR, cfg.ser_cfg.get_lcr());

        p_sequencer.wb_sqr.unlock(this);
      end
      else begin
        case (op)
          0: write_reg(ral.regs.SCR, data);
          // Con DLAB=0 se leen IER, LCR, MCR, LSR, MSR y SCR; RBR e IIR los atiende el servicio
          1: begin
            bit [7:0] v;
            int unsigned addrs[6] = '{1, 3, 4, 5, 6, 7};
            byte_rd(addrs[$urandom_range(5, 0)], v);
          end
          2: debug_reads();
          default: begin
            bit [7:0] v;
            byte_rd(16 + $urandom_range(7, 0), v);
          end
        endcase
      end

      bus_guard.put(1);
    end
  endtask

  function int unsigned poll_cycles();

    if (cfg.sw_poll_max < 10000 &&
        $urandom_range(99, 0) < cfg.sw_poll_tail_pct)
      return $urandom_range(10000, cfg.sw_poll_max + 1);

    return $urandom_range(cfg.sw_poll_max, 0);
  endfunction

  task service_thread();
    int unsigned delay_cycles;

    while (!traffic_done) begin
      delay_cycles = poll_cycles();

      repeat (delay_cycles + 1) @(wb_vif.monitor_cb);

      if (traffic_done)
        break;

      if (service_mode == 0) begin
        service_poll();
      end
      else if (irq_vif.mon_cb.int_o === 1'b1) begin
        service_irq();
      end
      else if (service_mode == 2) begin
        service_poll();
      end
    end
  endtask

  task service_poll();
    uvm_status_e st;
    uvm_reg_data_t lsr;

    bus_guard.get(1);

    ral.regs.LSR.read(st, lsr, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_error("MAIN_VSEQ", "Error al consultar LSR")

    if (lsr[0])
      drain_rx();

    ral.regs.MSR.read(st, lsr, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_error("MAIN_VSEQ", "Error al consultar MSR")

    bus_guard.put(1);
  endtask

  task service_irq();
    uvm_status_e st;
    uvm_reg_data_t iir;
    int unsigned n_chars;
    longint unsigned delay_cycles;

    if ($urandom_range(99, 0) < cfg.sw_ignore_pct)
      return;

    if (cfg.sw_service_delay_max < 100 &&
        $urandom_range(99, 0) < cfg.sw_service_tail_pct)
      n_chars = $urandom_range(100, cfg.sw_service_delay_max + 1);
    else
      n_chars = $urandom_range(cfg.sw_service_delay_max, 0);

    // Esperamos la latencia medida en tiempos de caracter.
    delay_cycles = 16 * longint'(cfg.ser_cfg.dl) * 12 * n_chars;

    repeat (delay_cycles) @(wb_vif.monitor_cb);

    bus_guard.get(1);

    ral.regs.IIR.read(st, iir, .parent(this));

    if (st != UVM_IS_OK)
      `uvm_error("MAIN_VSEQ", "Error al leer IIR")

    case (iir[3:0])
      4'h6: begin
        uvm_reg_data_t lsr;
        ral.regs.LSR.read(st, lsr, .parent(this));
      end

      4'h4, 4'hC: drain_rx();

      4'h0: begin
        uvm_reg_data_t msr;
        ral.regs.MSR.read(st, msr, .parent(this));
      end

      4'h2: ; // Leer IIR atiende THRE.

      default: ;
    endcase

    bus_guard.put(1);
  endtask

  task close_uart();
    uvm_status_e st;
    uvm_reg_data_t lsr;
    int unsigned max_polls;

    if (cfg.ser_cfg.dl == 0) begin
      `uvm_info("MAIN_VSEQ",
        "DL=0: no se espera trafico serie", UVM_LOW)
      return;
    end

    max_polls = cfg.ser_cfg.tx_payload_abs_max * 12 + 64;

    for (int i = 0; i < max_polls; i++) begin
      ral.regs.LSR.read(st, lsr, .parent(this));

      if (st != UVM_IS_OK)
        `uvm_fatal("MAIN_VSEQ",
          "No se pudo consultar LSR al cerrar")

      if (lsr[0])
        drain_rx();

      if (irq_vif.mon_cb.int_o === 1'b1)
        service_irq();

      if (lsr[6:5] == 2'b11 &&
          ser_vif.mon_cb.stx === 1'b1 &&
          irq_vif.mon_cb.int_o === 1'b0) begin

        `uvm_info("MAIN_VSEQ",
          "TX vacio y linea en reposo", UVM_LOW)
        return;
      end

      repeat (16 * cfg.ser_cfg.dl) @(wb_vif.monitor_cb);
    end

    `uvm_warning("MAIN_VSEQ",
      "No se confirmo el cierre dentro del limite")
  endtask

  task drain_rx();
    uvm_status_e st;
    uvm_reg_data_t lsr;
    uvm_reg_data_t rx_data;

    repeat (cfg.sw_drain_max) begin
      ral.regs.LSR.read(st, lsr, .parent(this));

      if (st != UVM_IS_OK || !lsr[0])
        break;

      ral.regs.RBR.read(st, rx_data, .parent(this));

      if (st != UVM_IS_OK)
        `uvm_error("MAIN_VSEQ", "Error al leer RBR")
    end
  endtask

  // Fase final y accesos crudos al bus (dueño: Diego)
  `include "uart_post_phase.svh"

endclass : uart_main_vseq
