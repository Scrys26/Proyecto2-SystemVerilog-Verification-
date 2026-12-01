// Igual que uart_base_test, pero al final corre la fase de cierre de cobertura
// (uart_cov_close_vseq): accesos a todos los registros, cambios a mitad de corrida y reset a mitad de trama.
// Uso: make run TEST=uart_full_test SEED=...
class uart_full_test extends uart_base_test;
  `uvm_component_utils(uart_full_test)

  function new(string name = "uart_full_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    uart_main_vseq::type_id::set_type_override(uart_cov_close_vseq::get_type());
    super.build_phase(phase);
  endfunction

endclass : uart_full_test
