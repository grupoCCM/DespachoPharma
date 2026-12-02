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

(async () => {
  const inputs = {
    rec_item: { value: "synthetic-code" }, rec_qty: { value: "2" },
    rec_sale: { value: "123" }, rec_voucher: { value: "TEST-10" },
    rec_lot: { value: "TEST-LOT" }, rec_expiry: { value: "2027-03" },
    delivery_no: { value: "1" }
  };
  const block = history.slice(history.indexOf("    let currentReconciliation = null;"),
    history.indexOf("    async function openDetailByDeliveryNo"));
  const calls = [];
  const ctx = {
    el: key => inputs[key] ||= {},
    getSession: () => ({ role: ctx.role, token: "test-token" }),
    callRpc: (name, body) => {
      calls.push({ name, body });
      return Promise.resolve({ delivery_no: 10, qty: 1, already_registered: false });
    }
  };
  vm.runInNewContext(block + `
    currentReconciliation = { deliveryNo:1, date:"2026-01-01", items:new Map([["synthetic-code",1]]) };
    this.submit = submitReconciliation;
    this.refresh = updateReconciliationPreview;
  `, ctx);
  ctx.refresh();
  assert.match(inputs.rec_preview.textContent, /^1 pendiente/);
  const event = { preventDefault() {} };
  ctx.role = "dispatch";
  await ctx.submit(event);
  assert.equal(calls.length, 0);
  ctx.role = "admin";
  await Promise.all([ctx.submit(event), ctx.submit(event)]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].name, "rpc_dispatch_reconcile_partial");
  assert.equal(calls[0].body.p_invoiced_qty, 2);
  assert.equal(calls[0].body.p_delivery_no, 1);
  assert.equal(calls[0].body.p_expiry_month, "2027-03-01");
  assert.match(inputs.rec_feedback.textContent, /#10.*1 unidad/);
  assert.equal(inputs.rec_submit.disabled, true);
  console.log("Formulario admin: cantidad pendiente, RPC y proteccion contra doble envio OK");
})().catch(err => { console.error(err); process.exitCode = 1; });
