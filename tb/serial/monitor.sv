class monitor extends uvm_monitor;
  `uvm_component_utils(monitor)

  // Configuración de la prueba
  config_serie cfg;

  // Interfaces de monitorización
  virtual serial_if vif;

  // Variables de monitorización
  bit [7:0] rx_data;
  bit       rx_valid;
  bit       rx_error;
  bit       rx_break;

  // Constructor
  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  // Build phase
  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual serial_if)::get(this, "", "vif", vif)) begin
      `uvm_fatal("NOVIF", "Virtual interface not found")
    end
    if (!uvm_config_db#(config_serie)::get(this, "", "cfg", cfg)) begin
      `uvm_fatal("NOCFG", "Configuration object not found")
    end
  endfunction