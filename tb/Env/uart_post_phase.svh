// Fase final de la secuencia principal y accesos crudos al bus.
// Se incluye dentro de la clase uart_main_vseq (no es una prueba aparte).
// Después del tráfico normal, hace post_rounds operaciones sorteadas con UART_POST_OP_WEIGHTS:
//  - barrido de registros con DLAB en 0 y en 1, debug y direcciones fuera de mapa
//  - DL con la parte alta distinta de 0, IER y MCR subiendo y bajando
//  - loopback con todas las interrupciones y apagado de IER con interrupciones pendientes
//  - timeout con la FIFO vacía, RBR vacío, reset de FIFOs por FCR, break largo
//  - reset asíncrono en un momento al azar (UART_RST_EN / UART_RST_PCT)
// El tráfico de esta fase va en loopback: stx se queda en 1 y el monitor serie no ve tramas
// cortadas por un reset. Los scoreboards se resetean solos al ver wb_rst_i.
// Dueño: Diego.

  int unsigned cc_dl;           // divisor de la fase final (chico para que corra rápido)
  bit [7:0]    cc_lcr;          // formato de la fase final, sin break ni DLAB
  bit [1:0]    cc_tl;           // nivel de disparo de la fase final

  // ---------------------------------------------------------------- accesos crudos al bus

  // Un acceso Wishbone directo. Pasa por el monitor igual que los del RAL,
  // así que el predictor y los scoreboards lo ven.
  task raw_access(bit [`UART_ADDR_WIDTH-1:0] adr, bit [3:0] sel, bit we,
                  bit [31:0] dat, output bit [31:0] rdata);
    wishB_item it = wishB_item::type_id::create("cc_it");

    start_item(it, -1, p_sequencer.wb_sqr);
    if (!it.randomize() with {
          delay inside {[0 : 2]};
          stb_delay inside {[cfg.wb_cfg.wb_stb_delay_min : cfg.wb_cfg.wb_stb_delay_max]};
        })
      `uvm_fatal("POST", "No se pudo aleatorizar el acceso crudo")
    it.adr = adr;
    it.sel = sel;
    it.we  = we;
    it.dat = dat;
    finish_item(it);
    rdata = it.dat;
  endtask

  // Byte r en el carril que usa el adaptador del RAL (big endian dentro de la palabra)
  task byte_wr(int unsigned r, bit [7:0] v);
    bit [31:0] dummy;
    int k = 3 - (r % 4);
`ifdef DATA_BUS_WIDTH_8
    raw_access(r, 4'b0001, 1, {24'h0, v}, dummy);
`else
    raw_access(r, 4'b0001 << k, 1, 32'(v) << (8 * k), dummy);
`endif
  endtask

  task byte_rd(int unsigned r, output bit [7:0] v);
    bit [31:0] d;
    int k = 3 - (r % 4);
`ifdef DATA_BUS_WIDTH_8
    raw_access(r, 4'b0001, 0, 32'h0, d);
    v = d[7:0];
`else
    raw_access(r, 4'b0001 << k, 0, 32'h0, d);
    v = 8'(d >> (8 * k));
`endif
  endtask

  // Lecturas de los dos registros de debug de 32 bits: muestran LSR, IER, IIR, LCR, MSR,
  // FCR, MCR, niveles de FIFO y estados de las FSM en el momento de la lectura.
  task debug_reads();
`ifndef DATA_BUS_WIDTH_8
    bit [31:0] d;
    raw_access(8,  4'hF, 0, 32'h0, d);
    raw_access(12, 4'hF, 0, 32'h0, d);
`endif
  endtask

  task wait_cycles(int unsigned n);
    repeat (n) @(wb_vif.monitor_cb);
  endtask

  // Ciclos de reloj de una trama larga (12 bits) con el divisor de esta fase
  function int unsigned frame_cycles();
    return 16 * cc_dl * 12;
  endfunction

  // ---------------------------------------------------------------- configuración

  task set_line(bit [7:0] lcr, bit [15:0] dl);
    byte_wr(3, lcr | 8'h80);
    byte_wr(1, dl[15:8]);
    byte_wr(0, dl[7:0]);
    byte_wr(3, lcr);
  endtask

  // FCR con los bits reservados al azar (toggles de wb_dat_i en ese carril)
  task set_fcr(bit rx_rst, bit tx_rst);
    byte_wr(2, {cc_tl, 3'($urandom), tx_rst, rx_rst, 1'b1});
  endtask

  task reconfigure();
    cc_dl  = $urandom_range(4, 1);
    cc_lcr = {2'b00, 6'($urandom)};
    cc_tl  = 2'($urandom);
    set_line(cc_lcr, cc_dl);
    set_fcr(1, 1);
  endtask

  // Lee LSR y RBR hasta que no quede dato
  task drain();
    bit [7:0] v;
    for (int i = 0; i < 40; i++) begin
      byte_rd(5, v);
      if (!v[0])
        return;
      byte_rd(0, v);
    end
    `uvm_warning("POST", "La FIFO RX no se vació en 40 lecturas")
  endtask

  // Espera a que el transmisor quede vacío (LSR.TEMT) leyendo LSR, y saca lo que vaya llegando.
  // Así nunca se apaga el loopback con una trama a medias. Se lee RBR apenas DR=1,
  // a veces justo cuando entra otro carácter (pop y push en el mismo ciclo).
  // Ojo: DR baja un par de ciclos después de leer RBR, así que la lectura siguiente
  // puede encontrar la FIFO vacía; el modelo lo cuenta y no lo marca como error.
  task wait_tx_idle();
    bit [7:0] lsr;
    bit [7:0] v;
    int unsigned polls = 0;

    do begin
      byte_rd(5, lsr);
      if (lsr[0])
        byte_rd(0, v);
      polls++;
    end while (!lsr[6] && polls < 4000);

    if (polls >= 4000)
      `uvm_warning("POST", "El transmisor no quedó vacío")

    // El último carácter entra a la FIFO RX a mitad de su bit de parada
    wait_cycles(frame_cycles() / 4);
    drain();
  endtask

  // Manda n bytes en loopback y los va leyendo mientras llegan
  task stream(int unsigned n);
    for (int i = 0; i < n; i++)
      byte_wr(0, 8'($urandom));
    wait_tx_idle();
  endtask

  // ---------------------------------------------------------------- pasos

  // Fase final: post_rounds operaciones sorteadas con UART_POST_OP_WEIGHTS.
  // Cada operación deja el UART en reposo (FIFOs vacías y línea quieta) al terminar.
  task post_phase();
    bit [7:0] v;
    int unsigned total;
    int unsigned pick;
    int unsigned op;

    if (cfg.post_rounds == 0)
      return;

    `uvm_info("POST", $sformatf("Inicia la fase final: %0d operaciones", cfg.post_rounds), UVM_LOW)

    // Sin interrupciones mientras se cambia la línea
    byte_wr(1, 8'h00);
    reconfigure();

    repeat (cfg.post_rounds) begin
      total = cfg.post_op_weights.sum();
      pick = $urandom_range(total - 1, 0);
      op = 0;
      while (pick >= cfg.post_op_weights[op]) begin
        pick -= cfg.post_op_weights[op];
        op++;
      end

      case (op)
        0: reg_sweep();
        1: dl_toggle();
        2: ier_mcr_toggle();
        3: loop_irq();
        4: fifo_resets();
        5: loop_break();
        default: begin
          if (!cfg.rst_en)
            loop_irq();
          else if ($urandom_range(99, 0) < cfg.rst_pct)
            reset_at_pop();
          else
            reset_mid_frame();
        end
      endcase
    end

    // Al final se prueba que el UART sigue funcionando y se deja en reposo
    byte_wr(4, 8'h10);
    byte_wr(1, 8'($urandom_range(15, 0)));
    stream($urandom_range(6, 2));
    byte_wr(1, 8'h00);
    byte_wr(4, 8'h00);
    byte_rd(6, v);
    byte_rd(2, v);
    wait_cycles(4 * frame_cycles());

    `uvm_info("POST", "Terminó la fase final", UVM_LOW)
  endtask

  // Todas las direcciones con DLAB en 1 y en 0, debug y fuera de mapa
  task reg_sweep();
    bit [7:0]  v;
    bit [31:0] d;
    int unsigned order[8] = '{0, 1, 2, 3, 4, 5, 6, 7};

    // Con DLAB en 1 el RTL no aplica efectos de lectura en 0, 2, 5 y 6
    byte_wr(3, cc_lcr | 8'h80);
    order.shuffle();
    foreach (order[i])
      byte_rd(order[i], v);
    byte_wr(3, cc_lcr);

    // Con DLAB en 0, incluido RBR vacío
    order.shuffle();
    foreach (order[i])
      byte_rd(order[i], v);

`ifndef DATA_BUS_WIDTH_8
    // Registros de debug de 32 bits
    raw_access(8,  4'hF, 0, 32'h0, d);
    raw_access(12, 4'hF, 0, 32'h0, d);

    // wb_adr_i[4] en 1: fuera de mapa, el DUT devuelve 0
    repeat (4)
      byte_rd(16 + $urandom_range(7, 0), v);
`endif
  endtask

  // DL con la parte alta distinta de 0 y la baja al azar, y vuelta al valor de la fase
  task dl_toggle();
    bit [7:0] v;

    byte_wr(3, cc_lcr | 8'h80);
    byte_wr(1, 8'($urandom_range(255, 1)));
    byte_wr(0, 8'($urandom_range(255, 0)) | 8'hE0);
    byte_rd(0, v);
    byte_rd(1, v);
    byte_wr(1, 8'h00);
    byte_wr(0, 8'(cc_dl));
    byte_wr(3, cc_lcr);
  endtask

  // IER y MCR suben y bajan, con los bits reservados en 1
  task ier_mcr_toggle();
    bit [7:0] v;

    byte_wr(1, 8'hFF);
    wait_cycles(8);
    debug_reads();
    byte_rd(2, v);
    byte_wr(1, 8'h00);

    byte_wr(4, {3'($urandom), 5'h0F});
    wait_cycles(8);
    byte_wr(4, {3'($urandom), 5'h1F});
    wait_cycles(8);
    byte_wr(4, 8'h00);
    byte_rd(6, v);
    byte_rd(2, v);
  endtask

  // Loopback con todas las fuentes; luego se enmascaran con interrupciones pendientes
  task loop_irq();
    bit [7:0] v;
    int unsigned n = $urandom_range(12, 2);

    byte_wr(4, 8'h10);
    byte_wr(1, 8'h0F);

    for (int i = 0; i < n; i++)
      byte_wr(0, 8'($urandom));

    // En loopback MCR[3:0] maneja las entradas del módem: genera MSI
    for (int i = 0; i < n; i++) begin
      wait_cycles(frame_cycles() / 2);
      byte_wr(4, 8'h10 | 8'($urandom_range(15, 0)));
    end
    wait_cycles((n + 2) * frame_cycles());
    debug_reads();

    // RDA/TI/THRE/MS pendientes: IER en 0 las borra (rama "pnd && ier")
    byte_rd(2, v);
    byte_wr(1, 8'h00);
    debug_reads();
    byte_rd(2, v);
    byte_wr(1, 8'h0F);
    byte_rd(2, v);

    drain();
    byte_rd(0, v);  // RBR vacío
    byte_rd(6, v);

    // Timeout con la FIFO vacía y IER[0] en 1
    wait_cycles(6 * frame_cycles());
    byte_rd(2, v);
    byte_wr(1, 8'h00);
  endtask

  // Reset de FIFOs por FCR: RX con datos adentro y TX a mitad de transmisión
  task fifo_resets();
    bit [7:0] v;

    byte_wr(4, 8'h10);
    byte_wr(1, 8'h05);
    for (int i = 0; i < 3; i++)
      byte_wr(0, 8'($urandom));
    wait_cycles(5 * frame_cycles());
    debug_reads();
    set_fcr(1, 0);
    byte_rd(5, v);
    byte_rd(2, v);

    for (int i = 0; i < 6; i++)
      byte_wr(0, 8'($urandom));
    wait_cycles(frame_cycles() / 2);
    set_fcr(0, 1);
    wait_cycles(3 * frame_cycles());
    drain();
    byte_wr(1, 8'h00);
  endtask

  // Break en loopback. Con caracteres largos brc_value[7] queda en 1.
  task loop_break();
    bit [7:0] v;
    bit [7:0] lcr_b;

    lcr_b = $urandom_range(1, 0) ? {2'b00, 2'($urandom), 4'hF}
                                 : {2'b00, 6'($urandom)};
    byte_wr(4, 8'h10);
    byte_wr(3, lcr_b);
    byte_wr(1, 8'h04);
    byte_wr(3, lcr_b | 8'h40);
    wait_cycles(4 * frame_cycles());
    debug_reads();

    // RLS pendiente: se enmascara antes de leer LSR
    byte_rd(2, v);
    byte_wr(1, 8'h00);
    byte_wr(1, 8'h04);
    byte_rd(2, v);

    byte_wr(3, lcr_b);
    wait_cycles(3 * frame_cycles());
    drain();
    byte_rd(5, v);
    byte_wr(1, 8'h00);
    byte_wr(3, cc_lcr);
  endtask

  // Reset en un momento al azar mientras hay tramas en loopback
  task reset_mid_frame();
    int unsigned k = $urandom_range(6, 1);

    byte_wr(4, 8'h10 | 8'($urandom_range(15, 0)));
    byte_wr(1, 8'($urandom_range(15, 0)));
    for (int i = 0; i < k; i++)
      byte_wr(0, 8'($urandom));

    wait_cycles($urandom_range(k * frame_cycles(), 0));
    pulse_reset();
    reconfigure();
  endtask

  // Reset justo después de escribir THR con DL=1: el transmisor pasa por s_pop_byte
  // un solo ciclo, así que se prueba con 0 a 3 ciclos de espera para caer en él.
  task reset_at_pop();
    int unsigned k = $urandom_range(3, 0);

    cc_dl = 1;
    set_line(cc_lcr, 1);
    byte_wr(4, 8'h10);
    byte_wr(0, 8'($urandom));
    if (k != 0)
      wait_cycles(k);
    pulse_reset(0);
    reconfigure();
  endtask

  task pulse_reset(bit sync = 1);
    uvm_reg_hw_reset_seq chk;

    if (sync)
      @(wb_vif.monitor_cb);
    wb_vif.rst = 1'b1;
    ral.reset_model();
    wait_cycles($urandom_range(4, 1));
    wb_vif.rst = 1'b0;
    wait_cycles(3);

    `uvm_info("POST", "Reset a mitad de trama aplicado", UVM_MEDIUM)

    // Después del reset los registros deben volver a su valor inicial.
    // MSR y DEBUG1 (que lleva MSR adentro) no se revisan: sus bits altos siguen a los pines del módem.
    uvm_resource_db#(bit)::set({"REG::", ral.regs.MSR.get_full_name()},
                               "NO_REG_HW_RESET_TEST", 1, this);
    uvm_resource_db#(bit)::set({"REG::", ral.regs.DEBUG1.get_full_name()},
                               "NO_REG_HW_RESET_TEST", 1, this);
    chk = uvm_reg_hw_reset_seq::type_id::create("rst_chk");
    chk.model = ral.regs;
    chk.start(p_sequencer.wb_sqr, this);
  endtask
