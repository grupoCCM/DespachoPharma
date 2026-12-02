const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const root = path.join(__dirname, "..");
const audit = fs.readFileSync(path.join(root, "inventory-audit.html"), "utf8");
const history = fs.readFileSync(path.join(root, "history.html"), "utf8");
const elements = {};
const ctx = {
  el: key => elements[key] ||= {},
  units: value => String(value || 0),
  num: value => String(value || 0),
  fmtDate: value => value || "",
  esc: value => String(value ?? "").replaceAll("<", "&lt;"),
  movementBadge: () => ""
};
const render = audit.match(/^    function renderAudit\(data\)\{[\s\S]*?^    \}/m)[0];
vm.runInNewContext(render + "\nthis.render = renderAudit;", ctx);
const row = {
  movement_type: "partial_dispatch_reconciliation", status: "validated",
  voucher_no: "TEST-10", delivery_no: 10, qty_delta: 0, resolved: true,
  metadata: { delivered_qty: 1, physical_lot: "<test>", expiry_month: "2027-03-01",
    original_recorded_lots: ["LOTE-VIRTUAL"], original_delivery_no: 1, external_sale_no: 123 }
};
ctx.render({ movements: [row], summary: { in_qty: 0, out_qty: 1 } });
assert.match(elements.tbody_movements.innerHTML, /Salida conciliada/);
assert.match(elements.tbody_movements.innerHTML, /Sin efecto \(0\)/);
assert.match(elements.tbody_movements.innerHTML, /&lt;test>.*03\/2027.*LOTE-VIRTUAL/);
assert.match(elements.tbody_movements.innerHTML, /Original #1.*Venta 123.*TEST-10/);
assert.equal(elements.metric_in_out.textContent, "+0 / -1");
ctx.render({ movements: [{ ...row, status: "voided" }] });
assert.match(elements.tbody_movements.innerHTML, /Conciliación anulada/);
assert.match(history, /Motivo correccion,Venta ERP,Comprobante ERP/);
assert.match(history, /deliveryRef = [\s\S]*?d\.external_voucher_no/);
console.log("Conciliacion parcial: Kardex, saldo y referencias de exportacion OK");
