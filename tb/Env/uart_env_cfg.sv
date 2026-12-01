
class uart_env_cfg extends uvm_object;
  `uvm_object_utils(uart_env_cfg)

  config_wishB wb_cfg;
  config_serie ser_cfg;
  config_mod modem_cfg;

  int unsigned modem_steps = 20;

  int unsigned cfg_txn_min = 20;
  int unsigned cfg_txn_max = 200;

  int unsigned sw_mode_weights[3] = '{1, 1, 1};
  int unsigned sw_poll_max = 100;
  int unsigned sw_poll_tail_pct = 2;
  int unsigned sw_lsr_check_max = 4;
  int unsigned sw_service_delay_max = 8;
  int unsigned sw_service_tail_pct = 2;
  int unsigned sw_drain_max = 16;
  int unsigned sw_ignore_pct = 5;

  int unsigned reg_access_count = 4;
  int unsigned reg_dlab_pct = 20;
  int unsigned reg_bitbash_en = 0;
  int unsigned reg_access_en = 0;

  // Reset asíncrono en la fase final (ver uart_post_phase.svh). Activo por defecto:
  // el ambiente ya resetea modelos, RAL y scoreboards al ver wb_rst_i.
  int unsigned rst_en = 1;
  // De los resets, porcentaje que cae justo después de escribir THR con DL=1
  // (estado s_pop_byte del transmisor); el resto cae en un momento al azar de una trama.
  int unsigned rst_pct = 30;

  // Fase final de reconfiguración: cuántas operaciones al azar y con qué pesos.
  // Orden de los pesos: barrido de registros, DL, IER/MCR, loopback con IRQ,
  // reset de FIFOs por FCR, break en loopback, reset.
  int unsigned post_rounds = 8;
  int unsigned post_op_weights[7] = '{1, 1, 1, 2, 1, 1, 2};

  // Accesos a registros durante el tráfico (reconfig_thread). Orden de los pesos:
  // escritura de SCR, lectura de cualquier dirección, lectura de debug, lectura fuera de mapa.
  int unsigned reg_op_weights[4] = '{2, 3, 1, 1};

  // Chequeos dirigidos heredados (THRE/RDA/CTI/RLS/prioridad). Apagados por defecto:
  // la prueba base es aleatoria; se pueden prender como caso de esquina por plusarg.
  int unsigned dir_checks_en = 0;
  int unsigned prio_all_en = 0;

  string knob_trace[$];

  function new(string name = "uart_env_cfg");
    super.new(name);

    wb_cfg = config_wishB::type_id::create("wb_cfg");
    ser_cfg = config_serie::type_id::create("ser_cfg");
    modem_cfg = config_mod::type_id::create("modem_cfg");
  endfunction

  // Leemos los parametros del ambiente y de los agentes.
  function void parse_plusargs();
    uvm_cmdline_processor clp;
    string s;
    bit found;

    knob_trace.delete();

    read_int("UART_CFG_TXN_MIN", cfg_txn_min);
    read_int("UART_CFG_TXN_MAX", cfg_txn_max);

    clp = uvm_cmdline_processor::get_inst();

    found = clp.get_arg_value(
      "+UART_SW_MODE_WEIGHTS=", s) != 0;

    if (found) begin
      if ($sscanf(s, "%d,%d,%d",
                  sw_mode_weights[0],
                  sw_mode_weights[1],
                  sw_mode_weights[2]) != 3)
        `uvm_fatal("ENV_CFG",
          "UART_SW_MODE_WEIGHTS necesita tres valores")
    end

    log_knob("UART_SW_MODE_WEIGHTS",
             $sformatf("%p", sw_mode_weights), found);

    read_int("UART_SW_POLL_MAX", sw_poll_max);
    read_int("UART_SW_POLL_TAIL_PCT", sw_poll_tail_pct);
    read_int("UART_SW_LSR_CHECK_MAX", sw_lsr_check_max);
    read_int("UART_SW_SERVICE_DELAY_MAX", sw_service_delay_max);
    read_int("UART_SW_SERVICE_TAIL_PCT", sw_service_tail_pct);
    read_int("UART_SW_DRAIN_MAX", sw_drain_max);
    read_int("UART_SW_IGNORE_PCT", sw_ignore_pct);

    read_int("UART_REG_ACCESS_COUNT", reg_access_count);
    read_int("UART_REG_DLAB_PCT", reg_dlab_pct);
    read_int("UART_REG_BITBASH_EN", reg_bitbash_en);
    read_int("UART_REG_ACCESS_EN", reg_access_en);

    read_int("UART_RST_EN", rst_en);
    read_int("UART_RST_PCT", rst_pct);

    read_int("UART_POST_ROUNDS", post_rounds);

    found = clp.get_arg_value("+UART_POST_OP_WEIGHTS=", s) != 0;
    if (found) begin
      if ($sscanf(s, "%d,%d,%d,%d,%d,%d,%d",
                  post_op_weights[0], post_op_weights[1], post_op_weights[2],
                  post_op_weights[3], post_op_weights[4], post_op_weights[5],
                  post_op_weights[6]) != 7)
        `uvm_fatal("ENV_CFG", "UART_POST_OP_WEIGHTS necesita siete valores")
    end
    log_knob("UART_POST_OP_WEIGHTS", $sformatf("%p", post_op_weights), found);

    found = clp.get_arg_value("+UART_REG_OP_WEIGHTS=", s) != 0;
    if (found) begin
      if ($sscanf(s, "%d,%d,%d,%d",
                  reg_op_weights[0], reg_op_weights[1],
                  reg_op_weights[2], reg_op_weights[3]) != 4)
        `uvm_fatal("ENV_CFG", "UART_REG_OP_WEIGHTS necesita cuatro valores")
    end
    log_knob("UART_REG_OP_WEIGHTS", $sformatf("%p", reg_op_weights), found);

    read_int("UART_DIR_CHECKS_EN", dir_checks_en);
    read_int("UART_PRIO_ALL_EN", prio_all_en);

    // Cada agente lee sus propios knobs.
    wb_cfg.parse_plusargs();
    ser_cfg.parse_plusargs();
    modem_cfg.parse_plusargs();

    check_cfg();
  endfunction

  function void read_int(string name, ref int unsigned field);
    uvm_cmdline_processor clp;
    string s;
    bit found;
    int unsigned value;

    clp = uvm_cmdline_processor::get_inst();
    found = clp.get_arg_value({"+", name, "="}, s) != 0;

    if (found) begin
      if (s.len() == 0 ||
          s[0] == 8'h2d ||
          $sscanf(s, "%d", value) != 1)
        `uvm_fatal("ENV_CFG",
          {name, " necesita un entero sin signo"})

      field = value;
    end

    log_knob(name, $sformatf("%0d", field), found);
  endfunction

  function void log_knob(
    string name,
    string value,
    bit found
  );
    knob_trace.push_back(
      $sformatf("+%s=%s (%s)",
        name, value, found ? "plusarg" : "default"));
  endfunction

  function void check_cfg();

    if (wb_cfg == null ||
        ser_cfg == null ||
        modem_cfg == null)
      `uvm_fatal("ENV_CFG",
        "Falta una configuracion de agente")

    if (cfg_txn_min < 1 || cfg_txn_max < cfg_txn_min)
      `uvm_fatal("ENV_CFG", "UART_CFG_TXN_MIN/MAX invalidos")

    if (sw_mode_weights.sum() == 0)
      `uvm_fatal("ENV_CFG",
        "UART_SW_MODE_WEIGHTS no puede ser toda 0")

    if (sw_poll_tail_pct > 100 ||
        sw_service_tail_pct > 100 ||
        sw_ignore_pct > 100 ||
        reg_dlab_pct > 100 ||
        rst_pct > 100)
      `uvm_fatal("ENV_CFG", "Porcentaje fuera de 0..100")

    if (sw_poll_max > 10000 ||
        sw_service_delay_max > 100)
      `uvm_fatal("ENV_CFG",
        "Retardos fuera del tope de su cola")

    if (sw_drain_max < 1 || sw_drain_max > 16)
      `uvm_fatal("ENV_CFG",
        "UART_SW_DRAIN_MAX fuera de 1..16")

    if (post_rounds > 1000)
      `uvm_fatal("ENV_CFG", "UART_POST_ROUNDS fuera de 0..1000")

    if (post_op_weights.sum() == 0 && post_rounds != 0)
      `uvm_fatal("ENV_CFG", "UART_POST_OP_WEIGHTS no puede ser toda 0")

    if (reg_op_weights.sum() == 0)
      `uvm_fatal("ENV_CFG", "UART_REG_OP_WEIGHTS no puede ser toda 0")

    if (reg_bitbash_en > 1 ||
        reg_access_en > 1 ||
        rst_en > 1 ||
        dir_checks_en > 1 ||
        prio_all_en > 1)
      `uvm_fatal("ENV_CFG",
        "Un habilitador debe valer 0 o 1")
  endfunction

  function void report_knobs();
    foreach (knob_trace[i])
      `uvm_info("KNOBS", knob_trace[i], UVM_LOW)

    `uvm_info("KNOBS",
      $sformatf("modem_steps=%0d (default interno)", modem_steps),
      UVM_LOW)
  endfunction

endclass : uart_env_cfg
