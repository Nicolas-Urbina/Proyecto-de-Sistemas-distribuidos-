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
const DELIVERY_STATES = ["pendiente", "asignada", "en_camino", "entregada"];
const VALID_DELIVERY_TRANSITIONS = {
  pendiente: ["asignada", "cancelada"],
  asignada: ["en_camino", "cancelada"],
  en_camino: ["entregada", "cancelada"],
  entregada: [],
  cancelada: []
};
const DELIVERY_STATE_LABELS = {
  pendiente: "Pendiente",
  asignada: "Asignada",
  en_camino: "En camino",
  entregada: "Entregada",
  cancelada: "Cancelada"
};
const titles = {
  monitoreo: ["Monitoreo de Infraestructura", "Estado en tiempo real de balanceadores, microservicios y réplicas de BD"],
  pedidos: ["Pedidos y Transacciones", "Operaciones de negocio coordinadas por Gateway (TS) y Dominio (Python)"],
  auditoria: ["Auditoría y Eventos", "Trazabilidad de operaciones y eventos de failover almacenados en MongoDB"]
};

let infraGroups = [];
let orders = [];
let auditLogs = [];
let selectedOrderId = null;
let deliveryHistory = [];
let deliveryHistoryError = "";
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
        const lag = node.replication_lag_bytes;
        const lagValue = Number(lag);
        const lagText = lag === null || lag === undefined || !Number.isFinite(lagValue)
          ? ""
          : ` · Lag: ${lagValue.toLocaleString()} B`;
        return `
          <div class="node-card ${isDown ? "down" : ""}">
            <div class="node-top">
              <span class="node-name">${escapeHtml(node.id)}</span>
              ${statusBadge(node.state, role)}
            </div>
            <div class="node-meta">
              <span>${escapeHtml(node.tech || "—")}</span>
              <span>${escapeHtml(node.health || node.detail || "")}${escapeHtml(lagText)}</span>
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

function deliveryStatusLabel(status) {
  const normalized = String(status || "").toLowerCase();
  return DELIVERY_STATE_LABELS[normalized] || normalized || "Estado desconocido";
}

function deliveryStatusClass(status) {
  if (status === "entregada") return "online";
  if (status === "cancelada") return "down";
  if (status === "asignada" || status === "en_camino") return "primary";
  return "warning";
}

function renderDeliveryProgress(status) {
  const cancelled = status === "cancelada";
  const lastRecordedState = [...deliveryHistory].reverse()
    .map(item => String(item.estado || "").toLowerCase())
    .find(state => state !== "cancelada" && DELIVERY_STATES.includes(state));
  const currentIndex = cancelled
    ? Math.max(0, DELIVERY_STATES.indexOf(lastRecordedState || "pendiente"))
    : Math.max(0, DELIVERY_STATES.indexOf(status));
  const progress = Math.round((currentIndex / (DELIVERY_STATES.length - 1)) * 100);
  const steps = DELIVERY_STATES.map((state, index) => {
    let stepClass = "upcoming";
    if (cancelled) {
      if (index < currentIndex) stepClass = "complete";
      else if (index === currentIndex) stepClass = "interrupted";
    } else if (index < currentIndex || status === "entregada") {
      stepClass = "complete";
    } else if (index === currentIndex) {
      stepClass = "current";
    }
    return `<li class="progress-step ${stepClass}" ${stepClass === "current" ? 'aria-current="step"' : ""}>
      <span class="progress-marker">${stepClass === "complete" ? "✓" : index + 1}</span>
      <span>${deliveryStatusLabel(state)}</span>
    </li>`;
  }).join("");
  return `
    <div class="delivery-progress ${cancelled ? "is-cancelled" : ""}">
      <div class="progress-track" aria-hidden="true"><span style="width:${progress}%"></span></div>
      <ol class="progress-steps">${steps}</ol>
      ${cancelled ? '<p class="cancelled-note">Entrega cancelada; no se considera completada.</p>' : ""}
    </div>`;
}

function renderDeliveryHistory(orderId) {
  const stateEvents = deliveryHistory.map(item => ({
    time: item.fecha,
    title: `Estado: ${deliveryStatusLabel(item.estado)}`,
    detail: "",
    kind: "state"
  }));
  const assignmentEvents = auditLogs
    .filter(log => log.transactionId === orderId && /^REPARTIDOR_(ASIGNADO|REASIGNADO)$/.test(String(log.type).toUpperCase()))
    .map(log => {
      const eventType = String(log.type).toUpperCase();
      return {
        time: log.time,
        title: eventType === "REPARTIDOR_REASIGNADO" ? "Repartidor cambiado" : "Repartidor asignado",
        detail: log.detail,
        kind: "audit"
      };
    });
  const events = [...stateEvents, ...assignmentEvents]
    .sort((left, right) => new Date(left.time || 0) - new Date(right.time || 0));
  if (!events.length) return '<p class="empty-state">Todavía no hay movimientos de seguimiento.</p>';
  return `<ol class="history-list">${events.map(item => `
    <li class="history-item ${item.kind}">
      <span class="history-marker" aria-hidden="true"></span>
      <div class="history-content">
        <div class="history-heading">
          <strong>${escapeHtml(item.title)}</strong>
          <time>${escapeHtml(formatDate(item.time))}</time>
        </div>
        ${item.detail ? `<p>${escapeHtml(item.detail)}</p>` : ""}
      </div>
    </li>`).join("")}</ol>`;
}

function renderSelectedOrder() {
  const empty = document.getElementById("order-empty");
  const detail = document.getElementById("order-detail-content");
  const order = orders.find(item => String(item.pedido_id) === selectedOrderId);
  if (!order) {
    empty.classList.remove("hidden");
    detail.classList.add("hidden");
    return;
  }

  const id = String(order.pedido_id);
  const state = String(order.estado || "pendiente").toLowerCase();
  const transitions = VALID_DELIVERY_TRANSITIONS[state] || [];
  const canAssign = state === "pendiente" || state === "asignada";
  const couriers = [...new Set([...REPARTIDORES, order.repartidor].filter(Boolean))];
  const courierOptions = [
    `<option value="" disabled ${order.repartidor ? "" : "selected"}>Selecciona repartidor</option>`,
    ...couriers.map(name => `<option value="${escapeHtml(name)}" ${name === order.repartidor ? "selected" : ""}>${escapeHtml(name)}</option>`)
  ].join("");
  const assignmentControl = canAssign
    ? `<form id="delivery-assign-form" class="delivery-control-form">
        <label for="selected-repartidor">${state === "asignada" ? "Cambiar repartidor" : "Asignar repartidor"}</label>
        <div class="control-action-row">
          <select id="selected-repartidor" required>${courierOptions}</select>
          <button type="submit" class="btn btn-primary" id="assign-courier-button">
            ${state === "asignada" ? "Guardar cambio" : "Asignar"}
          </button>
        </div>
      </form>`
    : `<div class="delivery-control-note">La asignación queda cerrada cuando el pedido inicia el reparto.</div>`;
  const stateOptions = transitions.length
    ? transitions.map(next => `<option value="${next}">${deliveryStatusLabel(next)}</option>`).join("")
    : '<option value="" selected disabled>Sin cambios disponibles</option>';

  empty.classList.add("hidden");
  detail.classList.remove("hidden");
  detail.innerHTML = `
    <div class="delivery-detail-header">
      <div>
        <p class="eyebrow">Pedido seleccionado</p>
        <h3>${escapeHtml(order.cliente || "Cliente sin nombre")}</h3>
        <code class="order-id">${escapeHtml(id)}</code>
      </div>
      <span class="status-badge ${deliveryStatusClass(state)}">${escapeHtml(deliveryStatusLabel(state))}</span>
    </div>
    <div class="order-facts">
      <div><span>Dirección</span><strong>${escapeHtml(order.direccion || "—")}</strong></div>
      <div><span>Descripción</span><strong>${escapeHtml(order.descripcion || "—")}</strong></div>
      <div><span>Repartidor</span><strong>${escapeHtml(order.repartidor || "Sin asignar")}</strong></div>
      <div><span>Estado actual</span><strong>${escapeHtml(deliveryStatusLabel(state))}</strong></div>
    </div>
    <section class="progress-section" aria-label="Progreso de la entrega">
      <div class="section-heading compact-heading">
        <h4>Progreso</h4>
        ${state === "cancelada" ? '<span class="status-badge down">Cancelada</span>' : ""}
      </div>
      ${renderDeliveryProgress(state)}
    </section>
    <section class="delivery-controls" aria-label="Acciones del pedido">
      ${assignmentControl}
      <form id="delivery-state-form" class="delivery-control-form">
        <label for="delivery-next-state">Actualizar estado</label>
        <div class="control-action-row">
          <select id="delivery-next-state" ${transitions.length ? "required" : "disabled"}>${stateOptions}</select>
          <button type="submit" class="btn btn-primary" ${transitions.length ? "" : "disabled"}>Actualizar</button>
        </div>
      </form>
    </section>
    <section class="delivery-history-section">
      <div class="section-heading compact-heading">
        <div>
          <h4>Seguimiento e historial</h4>
          <p class="card-desc">Cambios de estado y registros de asignación, en orden cronológico.</p>
        </div>
        <button type="button" class="btn btn-small btn-secondary" data-action="refresh-history">Actualizar</button>
      </div>
      ${deliveryHistoryError ? `<p class="inline-error">${escapeHtml(deliveryHistoryError)}</p>` : ""}
      ${renderDeliveryHistory(id)}
    </section>
    <div class="delivery-detail-footer">
      <span class="kpi-sub">Los cambios de estado permitidos se validan en el servicio de pedidos.</span>
      <button type="button" class="btn btn-outline-danger" data-action="delete-order">Eliminar pedido</button>
    </div>`;

  const courierSelect = document.getElementById("selected-repartidor");
  if (courierSelect) {
    const assignButton = document.getElementById("assign-courier-button");
    const updateAssignButton = () => {
      assignButton.disabled = !courierSelect.value || courierSelect.value === order.repartidor;
    };
    updateAssignButton();
    courierSelect.addEventListener("change", updateAssignButton);
  }
}

function renderOrders(filterText = document.getElementById("order-search").value) {
  const query = filterText.trim().toLocaleLowerCase("es-CL");
  const filtered = orders.filter(order =>
    [order.pedido_id, order.cliente, order.direccion, order.descripcion, order.repartidor, deliveryStatusLabel(order.estado)]
      .some(value => String(value || "").toLocaleLowerCase("es-CL").includes(query))
  );
  const orderList = document.getElementById("order-list");
  document.getElementById("order-count").textContent = `${orders.length} ${orders.length === 1 ? "pedido" : "pedidos"}`;
  if (!orders.some(order => String(order.pedido_id) === selectedOrderId)) {
    selectedOrderId = orders.length ? String(orders[0].pedido_id) : null;
    deliveryHistory = [];
    deliveryHistoryError = "";
  }
  orderList.innerHTML = filtered.length
    ? filtered.map(order => {
      const id = String(order.pedido_id || "");
      const state = String(order.estado || "pendiente").toLowerCase();
      return `<button type="button" class="order-list-item ${id === selectedOrderId ? "selected" : ""}"
          data-order-id="${escapeHtml(id)}" role="option" aria-selected="${id === selectedOrderId}">
        <span class="order-list-main">
          <strong>${escapeHtml(order.cliente || "Cliente sin nombre")}</strong>
          <small>${escapeHtml(order.direccion || "Sin dirección")}</small>
          <code>${escapeHtml(id)}</code>
        </span>
        <span class="status-badge ${deliveryStatusClass(state)}">${escapeHtml(deliveryStatusLabel(state))}</span>
      </button>`;
    }).join("")
    : `<p class="empty-state">${orders.length ? "No hay pedidos que coincidan con la búsqueda." : "Aún no hay pedidos registrados."}</p>`;
  renderSelectedOrder();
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
  const records = auditLogs.filter(log =>
    log.transactionId && /^TRANSACCION_/i.test(String(log.type))
  );
  document.getElementById("transaction-count").textContent =
    `${records.length} ${records.length === 1 ? "movimiento" : "movimientos"}`;
  document.getElementById("transactions-tbody").innerHTML = records.length
    ? records.map(log => `
      <tr>
        <td>${escapeHtml(formatDate(log.time))}</td>
        <td><strong>${escapeHtml(log.transactionId)}</strong></td>
        <td>${escapeHtml(log.type)}</td>
        <td>${escapeHtml(log.detail)}</td>
        <td>${escapeHtml(log.source)}</td>
        <td class="table-actions">
          <button class="btn btn-small btn-outline-danger" data-action="delete-transaction" data-id="${escapeHtml(log.transactionId)}">Eliminar</button>
        </td>
      </tr>`).join("")
    : '<tr><td class="table-empty" colspan="6">Todavía no hay transacciones en la auditoría.</td></tr>';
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
  if (selectedOrderId) await loadDeliveryHistory(selectedOrderId);
}

async function loadDeliveryHistory(orderId) {
  if (!orderId) return;
  deliveryHistory = [];
  deliveryHistoryError = "";
  renderSelectedOrder();
  try {
    const { payload } = await request(`${API.delivery}/${encodeURIComponent(orderId)}`);
    if (selectedOrderId !== orderId) return;
    deliveryHistory = Array.isArray(payload.historial) ? payload.historial : [];
    renderSelectedOrder();
  } catch (error) {
    if (selectedOrderId !== orderId) return;
    deliveryHistoryError = error.message || "No se pudo consultar el seguimiento.";
    renderSelectedOrder();
  }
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
  renderSelectedOrder();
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
    selectedOrderId = String(pedido.pedido_id);
    deliveryHistory = [];
    deliveryHistoryError = "";
    form.reset();
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` No se pudieron actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`Pedido ${pedido.pedido_id} creado y seleccionado. Asígnale un repartidor desde su ficha. ${processorSummary(result.response)}${refreshMessage}`, refreshErrors.length ? "warning" : "info");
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
  const form = event.currentTarget;
  const button = form.querySelector('button[type="submit"]');
  const transaction = transactionPayload();
  button.disabled = true;
  try {
    const { payload, response } = await request(API.transactions, {
      method: "POST",
      body: JSON.stringify(transaction)
    });
    const id = payload.transaccion?.transaccion_id || "sin identificador";
    form.reset();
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

async function assignSelectedOrder(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector('button[type="submit"]');
  const orderId = selectedOrderId;
  const repartidor = document.getElementById("selected-repartidor").value;
  if (!orderId || !repartidor) return;
  button.disabled = true;
  try {
    const result = await request(API.assign, {
      method: "POST",
      body: JSON.stringify({ pedido_id: orderId, repartidor })
    });
    const reassigned = result.payload.entrega?.reasignado === true;
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` Error al actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(
      `${reassigned ? "Repartidor cambiado" : "Repartidor asignado"} al pedido ${orderId}: ${repartidor}. ${processorSummary(result.response)}${refreshMessage}`,
      refreshErrors.length ? "warning" : "info"
    );
  } catch (error) {
    showAlert(`No se pudo asignar o cambiar el repartidor del pedido ${orderId}: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

async function updateSelectedOrderState(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector('button[type="submit"]');
  const orderId = selectedOrderId;
  const state = document.getElementById("delivery-next-state").value;
  if (!orderId || !state) return;
  button.disabled = true;
  try {
    const result = await request(`${API.delivery}/${encodeURIComponent(orderId)}/estado`, {
      method: "PATCH",
      body: JSON.stringify({ estado: state })
    });
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` Error al actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`Estado del pedido ${orderId} actualizado a ${deliveryStatusLabel(state)}. ${processorSummary(result.response)}${refreshMessage}`, refreshErrors.length ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo actualizar el estado del pedido ${orderId}: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

function handleOrderSelect(event) {
  const button = event.target.closest("button[data-order-id]");
  if (!button) return;
  selectedOrderId = button.dataset.orderId;
  deliveryHistory = [];
  deliveryHistoryError = "";
  renderOrders();
  loadDeliveryHistory(selectedOrderId);
}

function handleOrderDetailAction(event) {
  const button = event.target.closest("button[data-action]");
  if (!button) return;
  const { action } = button.dataset;
  if (action === "refresh-history") {
    button.disabled = true;
    loadDeliveryHistory(selectedOrderId).finally(() => { button.disabled = false; });
  } else if (action === "delete-order") {
    deleteSelectedOrder(button);
  }
}

async function deleteSelectedOrder(button) {
  const id = selectedOrderId;
  if (!id || !window.confirm(`¿Eliminar la transacción ${id}, el pedido asociado y sus auditorías?`)) return;
  button.disabled = true;
  try {
    const result = await request(`${API.removeTransaction}/${encodeURIComponent(id)}`, { method: "DELETE" });
    orderProcessors.delete(id);
    selectedOrderId = null;
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` Error al actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`Pedido ${id}, transacción asociada y auditorías eliminados. ${processorSummary(result.response)}${refreshMessage}`, refreshErrors.length ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo eliminar el pedido ${id}: ${error.message}`, "danger");
  } finally {
    button.disabled = false;
  }
}

async function handleOrderAction(event) {
  const button = event.target.closest("button[data-action]");
  if (!button) return;
  const { action, id } = button.dataset;
  if (action !== "delete-transaction" || !id) return;

  button.disabled = true;
  try {
    if (!window.confirm(`¿Eliminar la transacción ${id}, el pedido asociado y sus auditorías?`)) return;
    const result = await request(`${API.removeTransaction}/${encodeURIComponent(id)}`, { method: "DELETE" });
    orderProcessors.delete(id);
    if (selectedOrderId === id) selectedOrderId = null;
    const refreshErrors = await reloadOrderAndAudit();
    const refreshMessage = refreshErrors.length ? ` Error al actualizar las vistas: ${refreshErrors.join(" · ")}` : "";
    showAlert(`Transacción ${id}, pedido asociado y auditorías eliminados. ${processorSummary(result.response)}${refreshMessage}`, refreshErrors.length ? "warning" : "info");
  } catch (error) {
    showAlert(`No se pudo eliminar la transacción ${id}: ${error.message}`, "danger");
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
document.getElementById("order-list").addEventListener("click", handleOrderSelect);
document.getElementById("order-detail-content").addEventListener("click", handleOrderDetailAction);
document.getElementById("order-detail-content").addEventListener("submit", event => {
  if (event.target.id === "delivery-assign-form") assignSelectedOrder(event);
  if (event.target.id === "delivery-state-form") updateSelectedOrderState(event);
});
document.getElementById("transactions-tbody").addEventListener("click", handleOrderAction);
document.getElementById("order-search").addEventListener("input", event => renderOrders(event.target.value));
document.getElementById("audit-filter-type").addEventListener("change", renderAudit);
document.getElementById("audit-search").addEventListener("input", renderAudit);

hideAlert();
refreshAll();
window.setInterval(() => {
  if (document.visibilityState === "visible" && !burstInProgress) refreshAll();
}, 15000);
