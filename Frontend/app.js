const API = {
  orders: "/api/pedidos",
  transactions: "/api/transacciones",
  audit: "/api/auditoria",
  monitoring: "/api/monitoring",
  assign: "/api/entregas/asignar",
  delivery: "/api/entregas",
  removeTransaction: "/api/transacciones"
};

const REPARTIDORES = ["Carlos Muñoz", "Valentina Soto", "Matías Paredes"];
const titles = {
  monitoreo: ["Monitoreo de Infraestructura", "Estado en tiempo real de balanceadores, microservicios y réplicas de BD"],
  pedidos: ["Pedidos y Transacciones", "Operaciones de negocio coordinadas por Gateway (TS) y Dominio (Python)"],
  auditoria: ["Auditoría y Eventos", "Trazabilidad de operaciones y eventos de failover almacenados en MongoDB"]
};

let infraGroups = [];
let orders = [];
let auditLogs = [];
let orderProcessors = new Map();
let activeAInstance = "—";
let activeBInstance = "—";
let activeCInstance = "—";
let refreshInProgress = false;
let burstInProgress = false;
let alertOwner = null;
const seenSystemEvents = new Set();

class ApiError extends Error {
  constructor(message, status, payload) {
    super(message);
    this.status = status;
    this.payload = payload;
  }
}

function escapeHtml(value) {
  return String(value ?? "").replace(/[&<>"']/g, character => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    "\"": "&quot;",
    "'": "&#39;"
  })[character]);
}

function errorMessage(payload, fallback) {
  if (typeof payload === "string" && payload) return payload;
  if (payload && typeof payload === "object") {
    return payload.mensaje || payload.error || payload.detail || payload.detalle || fallback;
  }
  return fallback;
}

async function request(path, options = {}) {
  let response;
  try {
    response = await fetch(path, {
      ...options,
      headers: {
        ...(options.body ? { "Content-Type": "application/json" } : {}),
        ...options.headers
      }
    });
  } catch (error) {
    updateConnectionStatus(false);
    throw error;
  }
  activeAInstance = response.headers.get("X-Instance-ID") || activeAInstance;
  activeBInstance = response.headers.get("X-Modulo-B-Instance") || activeBInstance;
  activeCInstance = response.headers.get("X-Modulo-C-Instance") || activeCInstance;
  updateConnectionStatus(true);
  document.getElementById("request-instances").textContent = `Última petición: ${processorSummary(response)}`;

  const text = await response.text();
  let payload = null;
  if (text) {
    try {
      payload = JSON.parse(text);
    } catch {
      payload = text;
    }
  }
  if (!response.ok) {
    throw new ApiError(errorMessage(payload, `La solicitud falló (HTTP ${response.status}).`), response.status, payload);
  }
  return { payload, response };
}

function updateConnectionStatus(connected) {
  const dot = document.getElementById("connection-dot");
  dot.className = `status-dot ${connected ? "online" : "down"}`;
  document.getElementById("connection-label").textContent = connected
    ? `Gateway A: ${activeAInstance}`
    : "Gateway no disponible";
}

function showAlert(message, type = "info", owner = "operation") {
  alertOwner = owner;
  const banner = document.getElementById("alert-banner");
  banner.textContent = message;
  banner.className = `alert-banner ${type}`;
}

function hideAlert(owner) {
  if (owner && alertOwner !== owner) return;
  alertOwner = null;
  document.getElementById("alert-banner").className = "alert-banner hidden";
}

function statusBadge(status, role) {
  const isDown = status === "down";
  const normalizedRole = String(role || "desconocido");
  const badgeClass = isDown
    ? "down"
    : normalizedRole.toLowerCase() === "primary"
      ? "primary"
      : ["replica", "secondary"].includes(normalizedRole.toLowerCase())
        ? "replica"
        : status === "online"
          ? "online"
          : "warning";
  const label = isDown ? "CAÍDO" : status === "starting" ? "Iniciando" : status === "unknown" ? "No disponible" : normalizedRole;
  return `<span class="status-badge ${badgeClass}">${escapeHtml(label)}</span>`;
}

function renderInfra() {
  const container = document.getElementById("infra-container");
  const nodes = infraGroups.flatMap(group => group.nodes || []);
  const active = nodes.filter(node => node.state === "online").length;
  const total = nodes.length;

  if (!infraGroups.length) {
    container.innerHTML = '<div class="infra-group"><p class="card-desc">No hay información de infraestructura disponible.</p></div>';
  } else {
    container.innerHTML = infraGroups.map(group => {
      const cards = (group.nodes || []).map(node => {
        const isDown = node.state === "down";
        const role = node.role || "desconocido";
        return `
          <div class="node-card ${isDown ? "down" : ""}">
            <div class="node-top">
              <span class="node-name">${escapeHtml(node.id)}</span>
              ${statusBadge(node.state, role)}
            </div>
            <div class="node-meta">
              <span>${escapeHtml(node.tech || "—")}</span>
              <span>${escapeHtml(node.health || node.detail || "")}</span>
            </div>
          </div>`;
      }).join("");
      return `
        <div class="infra-group">
          <div class="infra-group-header">
            <h3>${escapeHtml(group.group)}</h3>
            <span class="infra-tag">${escapeHtml(group.tag || "")}</span>
          </div>
          <div class="node-grid">${cards}</div>
        </div>`;
    }).join("");
  }

  document.getElementById("health-summary").innerHTML =
    `Nodos activos: <strong>${total ? `${active} / ${total}` : "—"}</strong>`;
  document.getElementById("kpi-uptime").textContent =
    total ? `${Math.round((active / total) * 100)}%` : "—";
}

function updatePrimaryIndicators(snapshot) {
  document.getElementById("kpi-pg-primary").textContent = snapshot.postgres?.primary || "No disponible";
  const mongoPrimaries = (snapshot.mongo?.replica_sets || []).flatMap(replicaSet =>
    (replicaSet.members || [])
      .filter(member => String(member.state).toUpperCase() === "PRIMARY")
      .map(member => member.name)
  );
  document.getElementById("kpi-mongo-primary").textContent =
    mongoPrimaries.length ? mongoPrimaries.join(" / ") : "No disponible";
}

function processorSummary(response) {
  const headers = response?.headers;
  return `A: ${headers?.get("X-Instance-ID") || "no disponible"} · B: ${headers?.get("X-Modulo-B-Instance") || "no disponible"} · C: ${headers?.get("X-Modulo-C-Instance") || "no disponible"}`;
}

function auditCategory(log) {
  const type = String(log.type || log.evento || "").toUpperCase();
  if (type.includes("FAILOVER") || type === "ERROR" || type === "CONTAINER") return "FAILOVER";
  return "TX";
}

function normalizedAuditRecord(record) {
  const event = record.evento || record.type || "EVENTO";
  return {
    time: record.fecha_registro || record.timestamp || record.time || "",
    type: event,
    category: auditCategory({ type: event }),
    source: record.origen_ip || record.source || record.instance_id || activeCInstance || "Módulo C",
    detail: record.descripcion || record.detail || record.transaccion_id || "Evento sin descripción",
    result: record.result || record.estado || "REGISTRADO",
    transactionId: record.transaccion_id || record.transaction_id || "",
    amount: record.monto,
    currency: record.moneda
  };
}

function appendSystemEvents(events, errors) {
  const systemRecords = [];
  for (const event of events || []) {
    const key = `${event.time}|${event.source}|${event.detail}`;
    if (seenSystemEvents.has(key)) continue;
    seenSystemEvents.add(key);
    systemRecords.push(normalizedAuditRecord(event));
  }
  for (const detail of errors || []) {
    const key = `monitor-error|${detail}`;
    if (seenSystemEvents.has(key)) continue;
    seenSystemEvents.add(key);
    systemRecords.push(normalizedAuditRecord({
      time: new Date().toISOString(),
      type: "ERROR",
      source: "Monitor",
      detail,
      result: "DETECTADO"
    }));
  }
  if (seenSystemEvents.size > 2000) seenSystemEvents.clear();
  return systemRecords;
}

function renderOrders(filterText = document.getElementById("order-search").value) {
  const query = filterText.trim().toLocaleLowerCase("es-CL");
  const filtered = orders.filter(order =>
    [order.pedido_id, order.cliente, order.repartidor, order.estado]
      .some(value => String(value || "").toLocaleLowerCase("es-CL").includes(query))
  );
  document.getElementById("orders-tbody").innerHTML = filtered.map(order => {
    const id = String(order.pedido_id || "");
    const state = String(order.estado || "desconocido").toLowerCase();
    const statusClass = ["entregada", "entregado"].includes(state)
      ? "online"
      : ["asignada", "en_camino"].includes(state)
        ? "primary"
        : state === "cancelada"
          ? "down"
          : "warning";
    const processor = orderProcessors.get(id) || "No disponible";
    const assignControl = state === "pendiente"
      ? `<select class="search-input assign-picker" aria-label="Repartidor para ${escapeHtml(id)}">
           ${REPARTIDORES.map(name => `<option>${escapeHtml(name)}</option>`).join("")}
         </select>
         <button class="btn btn-small btn-primary" data-action="assign" data-id="${escapeHtml(id)}">Asignar</button>`
      : "";
    const nextState = state === "asignada" ? "en_camino" : state === "en_camino" ? "entregada" : "";
    const updateControl = [
      nextState
        ? `<button class="btn btn-small btn-outline-warning" data-action="state" data-id="${escapeHtml(id)}" data-state="${nextState}">Marcar ${nextState.replace("_", " ")}</button>`
        : "",
      ["pendiente", "asignada", "en_camino"].includes(state)
        ? `<button class="btn btn-small btn-outline-danger" data-action="state" data-id="${escapeHtml(id)}" data-state="cancelada">Cancelar</button>`
        : ""
    ].join("");
    return `
      <tr>
        <td><strong>${escapeHtml(id)}</strong></td>
        <td>${escapeHtml(order.cliente || "—")}</td>
        <td>${escapeHtml(order.repartidor || "Sin asignar")}</td>
        <td><code>${escapeHtml(processor)}</code></td>
        <td><span class="status-badge ${statusClass}">${escapeHtml(state)}</span></td>
        <td class="table-actions">
          ${assignControl}
          <button class="btn btn-small btn-outline-warning" data-action="track" data-id="${escapeHtml(id)}">Seguimiento</button>
          ${updateControl}
          <button class="btn btn-small btn-outline-danger" data-action="delete" data-id="${escapeHtml(id)}">Eliminar</button>
        </td>
      </tr>`;
  }).join("");
}

function renderAudit() {
  const typeFilter = document.getElementById("audit-filter-type").value;
  const query = document.getElementById("audit-search").value.toLocaleLowerCase("es-CL");
  const filtered = auditLogs.filter(log => {
    const categoryMatches = typeFilter === "ALL" || log.category === typeFilter;
    const text = `${log.type} ${log.source} ${log.detail} ${log.transactionId}`.toLocaleLowerCase("es-CL");
    return categoryMatches && text.includes(query);
  });
  document.getElementById("audit-tbody").innerHTML = filtered.map(log => {
    const resultClass = /error|fall|fail/i.test(log.result) ? "down" : "online";
    return `
      <tr>
        <td>${escapeHtml(formatDate(log.time))}</td>
        <td><span class="status-badge ${log.category === "FAILOVER" ? "warning" : "primary"}">${escapeHtml(log.type)}</span></td>
        <td><strong>${escapeHtml(log.source)}</strong></td>
        <td>${escapeHtml(log.detail)}</td>
        <td><span class="status-badge ${resultClass}">${escapeHtml(log.result)}</span></td>
      </tr>`;
  }).join("");
}

function renderTransactions() {
  const records = auditLogs.filter(log => log.category === "TX" && log.transactionId);
  document.getElementById("transactions-tbody").innerHTML = records.map(log => `
    <tr>
      <td>${escapeHtml(formatDate(log.time))}</td>
      <td><strong>${escapeHtml(log.transactionId)}</strong></td>
      <td>${escapeHtml(log.type)}</td>
      <td>${escapeHtml(log.detail)}</td>
      <td>${escapeHtml(log.source)}</td>
      <td class="table-actions">
        <button class="btn btn-small btn-outline-danger" data-action="delete-transaction" data-id="${escapeHtml(log.transactionId)}">Eliminar</button>
      </td>
    </tr>`).join("");
}

function formatDate(value) {
  if (!value) return "—";
  const parsed = new Date(value);
  return Number.isNaN(parsed.getTime()) ? String(value) : parsed.toLocaleString("es-CL");
}

async function loadMonitoring() {
  const started = performance.now();
  const { payload } = await request(API.monitoring);
  document.getElementById("kpi-latency").textContent = `${Math.round(performance.now() - started)} ms`;
  document.getElementById("last-updated").textContent =
    `Última actualización: ${new Date(payload.timestamp || Date.now()).toLocaleTimeString("es-CL")}`;
  infraGroups = Array.isArray(payload.groups) ? payload.groups : [];
  renderInfra();
  updatePrimaryIndicators(payload);
  const systemEvents = appendSystemEvents(payload.events, payload.errors);
  if (systemEvents.length) auditLogs = [...systemEvents, ...auditLogs].slice(0, 1000);
  renderAudit();
  renderTransactions();
  if (payload.errors?.length) {
    showAlert(`Monitoreo parcial: ${payload.errors.join(" · ")}`, "warning", "monitoring");
  } else {
    hideAlert("monitoring");
  }
}

async function loadOrders() {
  const { payload } = await request(API.orders);
  orders = Array.isArray(payload) ? payload : Array.isArray(payload.pedidos) ? payload.pedidos : [];
  renderOrders();
}

async function loadAudit() {
  const { payload } = await request(API.audit);
  if (!Array.isArray(payload)) throw new Error("La respuesta de auditoría no contiene una lista.");
  const systemRecords = auditLogs.filter(log => log.category === "FAILOVER");
  auditLogs = [...systemRecords, ...payload.map(normalizedAuditRecord)]
    .sort((left, right) => new Date(right.time || 0) - new Date(left.time || 0))
    .slice(0, 1000);
  renderAudit();
  renderTransactions();
}

async function refreshAll() {
  if (refreshInProgress) return;
  refreshInProgress = true;
  const button = document.getElementById("btn-refresh");
  button.disabled = true;
  try {
    const results = await Promise.allSettled([loadMonitoring(), loadOrders(), loadAudit()]);
    const failed = results.filter(result => result.status === "rejected");
    if (failed.length) {
      const message = failed.map(result => result.reason.message || "Error de consulta").join(" · ");
      showAlert(`No se pudieron actualizar todos los datos: ${message}`, "danger", "refresh");
      if (results[0].status === "rejected") {
        infraGroups = [];
        renderInfra();
        document.getElementById("kpi-pg-primary").textContent = "No disponible";
        document.getElementById("kpi-mongo-primary").textContent = "No disponible";
        document.getElementById("last-updated").textContent = "Última actualización: error";
      }
      if (results[1].status === "rejected") {
        orders = [];
        renderOrders();
      }
      if (results[2].status === "rejected") {
        auditLogs = auditLogs.filter(log => log.category === "FAILOVER");
        renderAudit();
        renderTransactions();
      }
    } else {
      hideAlert("refresh");
    }
  } finally {
    refreshInProgress = false;
    button.disabled = false;
  }
}

async function reloadOrderAndAudit() {
  const results = await Promise.allSettled([loadOrders(), loadAudit()]);
  if (results[0].status === "rejected") {
    orders = [];
    renderOrders();
  }
  if (results[1].status === "rejected") {
    auditLogs = auditLogs.filter(log => log.category === "FAILOVER");
    renderAudit();
    renderTransactions();
  }
  return results
    .filter(result => result.status === "rejected")
    .map(result => result.reason.message || "Error de actualización");
}

async function createOrder(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector('button[type="submit"]');
  button.disabled = true;
  const repartidor = document.getElementById("repartidor").value;
  let pedido;
  try {
    const result = await request(API.orders, {
      method: "POST",
      body: JSON.stringify({
        cliente: document.getElementById("cliente").value.trim(),
        direccion: document.getElementById("direccion").value.trim(),
        descripcion: document.getElementById("descripcion-pedido").value.trim()
      })
    });
    pedido = result.payload.pedido;
    if (!pedido?.pedido_id) throw new Error("El gateway no devolvió el identificador del pedido.");
    orderProcessors.set(pedido.pedido_id, result.response.headers.get("X-Modulo-B-Instance") || "No disponible");
    let assignmentMessage = "";
    let assignmentResult;
    try {
      assignmentResult = await request(API.assign, {
        method: "POST",
        body: JSON.stringify({ pedido_id: pedido.pedido_id, repartidor })
      });
      assignmentMessage = ` Repartidor ${repartidor} asignado.`;
    } catch (error) {
      assignmentMessage = ` El pedido se creó, pero no se pudo asignar el repartidor: ${error.message}`;
    }
    form.reset();
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` No se pudieron actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`Pedido ${pedido.pedido_id} creado.${assignmentMessage} ${processorSummary(result.response)}${assignmentResult ? ` · Asignación: ${processorSummary(assignmentResult.response)}` : ""}${refreshMessage}`, assignmentMessage || refreshErrors.length ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo crear el pedido: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

function transactionPayload(suffix = "") {
  const amount = Number(document.getElementById("tx-monto").value);
  const suffixText = suffix ? `-${suffix}` : "";
  const description = document.getElementById("tx-descripcion").value.trim();
  return {
    monto: amount,
    moneda: document.getElementById("tx-moneda").value.trim(),
    cuenta_origen: `${document.getElementById("tx-origen").value.trim()}${suffixText}`,
    cuenta_destino: `${document.getElementById("tx-destino").value.trim()}${suffixText}`,
    descripcion: suffix ? `${description} (${suffix})` : description
  };
}

async function createTransaction(event) {
  event.preventDefault();
  const button = event.currentTarget.querySelector('button[type="submit"]');
  button.disabled = true;
  try {
    const { payload, response } = await request(API.transactions, {
      method: "POST",
      body: JSON.stringify(transactionPayload())
    });
    const id = payload.transaccion?.transaccion_id || "sin identificador";
    let auditWarning = "";
    try {
      await loadAudit();
    } catch (error) {
      auditWarning = ` No se pudo actualizar la vista de auditoría: ${error.message}`;
    }
    showAlert(`Transacción ${id} registrada. ${processorSummary(response)}${auditWarning}`, auditWarning ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo registrar la transacción: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

function sleep(milliseconds) {
  return new Promise(resolve => setTimeout(resolve, milliseconds));
}

async function generateBurst(event) {
  event.preventDefault();
  const count = Number(document.getElementById("burst-count").value);
  const delay = Number(document.getElementById("burst-delay").value);
  if (!Number.isInteger(count) || count < 1 || count > 50 || !Number.isInteger(delay) || delay < 100 || delay > 10000) {
    showAlert("La ráfaga debe ser de 1–50 transacciones con 100–10000 ms entre envíos.", "warning");
    return;
  }
  if (!document.getElementById("transaction-form").reportValidity()) return;

  burstInProgress = true;
  const buttons = document.querySelectorAll("#transaction-form button, #burst-form button");
  buttons.forEach(button => { button.disabled = true; });
  const startedAt = Date.now();
  let completed = 0;
  let lastResponse;
  try {
    for (let index = 1; index <= count; index++) {
      const suffix = `${startedAt}-${index}`;
      const result = await request(API.transactions, {
        method: "POST",
        body: JSON.stringify(transactionPayload(suffix))
      });
      lastResponse = result.response;
      completed++;
      showAlert(`Ráfaga en curso: ${completed}/${count} transacciones registradas.`, "info");
      if (index < count) await sleep(delay);
    }
    try {
      await loadAudit();
    } catch (error) {
      showAlert(`Se registraron ${completed} transacciones, pero no se pudo actualizar la auditoría: ${error.message}`, "warning");
      return;
    }
    showAlert(`Ráfaga completada: ${completed} transacciones. ${processorSummary(lastResponse)}`, "info");
  } catch (error) {
    let auditWarning = "";
    try {
      await loadAudit();
    } catch (auditError) {
      auditWarning = ` Tampoco se pudo actualizar la auditoría: ${auditError.message}`;
    }
    showAlert(`Ráfaga detenida tras ${completed}/${count} transacciones: ${error.message}. No se reintentaron solicitudes.${auditWarning}`, "danger");
  } finally {
    burstInProgress = false;
    buttons.forEach(button => { button.disabled = false; });
  }
}

async function handleOrderAction(event) {
  const button = event.target.closest("button[data-action]");
  if (!button) return;
  const { action, id } = button.dataset;
  if (!id) return;

  button.disabled = true;
  try {
    let operationResponse;
    let operationMessage;
    if (action === "assign") {
      const row = button.closest("tr");
      const repartidor = row.querySelector(".assign-picker").value;
      const result = await request(API.assign, {
        method: "POST",
        body: JSON.stringify({ pedido_id: id, repartidor })
      });
      operationResponse = result.response;
      operationMessage = `Repartidor ${repartidor} asignado al pedido ${id}.`;
    } else if (action === "state") {
      const result = await request(`${API.delivery}/${encodeURIComponent(id)}/estado`, {
        method: "PATCH",
        body: JSON.stringify({ estado: button.dataset.state })
      });
      operationResponse = result.response;
      operationMessage = `Estado del pedido ${id} actualizado.`;
    } else if (action === "track") {
      const { payload, response } = await request(`${API.delivery}/${encodeURIComponent(id)}`);
      const history = (payload.historial || [])
        .map(item => `${item.estado} (${formatDate(item.fecha)})`)
        .join(" → ");
      operationResponse = response;
      operationMessage = `Seguimiento ${id}: ${payload.estado_actual || "sin estado"}. ${history || "Sin historial."}`;
    } else if (action === "delete" || action === "delete-transaction") {
      if (!window.confirm(`¿Eliminar la transacción ${id}, el pedido asociado y sus auditorías?`)) return;
      const result = await request(`${API.removeTransaction}/${encodeURIComponent(id)}`, { method: "DELETE" });
      operationResponse = result.response;
      orderProcessors.delete(id);
      operationMessage = `Transacción ${id}, pedido asociado y auditorías eliminados.`;
    }
    const refreshErrors = action === "track" ? [] : await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` Error al actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`${operationMessage} ${processorSummary(operationResponse)}${refreshMessage}`, refreshErrors.length ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo completar la operación para ${id}: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

document.querySelectorAll(".nav-btn").forEach(button => {
  button.addEventListener("click", () => {
    document.querySelectorAll(".nav-btn").forEach(item => item.classList.remove("active"));
    document.querySelectorAll(".tab-view").forEach(view => view.classList.remove("active"));
    button.classList.add("active");
    const target = button.dataset.tab;
    document.getElementById(`tab-${target}`).classList.add("active");
    document.getElementById("view-title").textContent = titles[target][0];
    document.getElementById("view-subtitle").textContent = titles[target][1];
  });
});

document.getElementById("btn-refresh").addEventListener("click", refreshAll);
document.getElementById("order-form").addEventListener("submit", createOrder);
document.getElementById("transaction-form").addEventListener("submit", createTransaction);
document.getElementById("burst-form").addEventListener("submit", generateBurst);
document.getElementById("orders-tbody").addEventListener("click", handleOrderAction);
document.getElementById("transactions-tbody").addEventListener("click", handleOrderAction);
document.getElementById("order-search").addEventListener("input", event => renderOrders(event.target.value));
document.getElementById("audit-filter-type").addEventListener("change", renderAudit);
document.getElementById("audit-search").addEventListener("input", renderAudit);

hideAlert();
refreshAll();
window.setInterval(() => {
  if (document.visibilityState === "visible" && !burstInProgress) refreshAll();
}, 15000);
