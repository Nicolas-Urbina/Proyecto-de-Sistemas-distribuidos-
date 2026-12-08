from fastapi import APIRouter, HTTPException
from sqlalchemy import text
from datetime import datetime, timezone
import uuid

from ..config import engine
from ..payloads import RespuestaTransaccion, PayloadTransaccion, PayloadPedido
from ..services import crear_pedido

router = APIRouter()

@router.post("/transacciones/", response_model=RespuestaTransaccion)
def procesar_transaccion(payload: PayloadTransaccion) -> RespuestaTransaccion:
    transaccion_id = str(uuid.uuid4())
    marca_de_tiempo = datetime.now(timezone.utc)
    estado = "RECIBIDO"
    with engine.begin() as connection:
        connection.execute(
            text(
                """
                INSERT INTO transacciones (
                    transaccion_id, estado, marca_de_tiempo
                )
                VALUES (
                    CAST(:transaccion_id AS UUID), :estado, :marca_de_tiempo
                )
                """
            ),
            {
                "transaccion_id": transaccion_id,
                "estado": estado,
                "marca_de_tiempo": marca_de_tiempo,
            },
        )

        # A usa este contrato para crear pedidos; se conserva el endpoint
        # para que las transacciones sigan funcionando de forma independiente.
        if payload.monto == 0 and payload.moneda == "N/A":
            pedido_payload = PayloadPedido(
                cliente=payload.cuenta_origen,
                direccion=payload.cuenta_destino,
                descripcion=payload.descripcion,
            )
            crear_pedido(connection, pedido_payload, transaccion_id)

    return RespuestaTransaccion(
        transaccion_id=transaccion_id,
        estado="pendiente" if payload.monto == 0 and payload.moneda == "N/A" else estado,
        marca_de_tiempo=marca_de_tiempo.isoformat(),
    )

@router.delete("/transacciones/{transaccion_id}", status_code=204)
def cancelar_transaccion(transaccion_id: str):
    with engine.begin() as connection:
        resultado = connection.execute(
            text(
                """
                DELETE FROM transacciones AS t
                USING transacciones_id_registry AS registry
                WHERE t.transaccion_id = registry.transaccion_id
                  AND t.marca_de_tiempo = registry.marca_de_tiempo
                  AND registry.transaccion_id = CAST(:transaccion_id AS UUID)
                """
            ),
            {"transaccion_id": transaccion_id},
        )
        connection.execute(
            text("DELETE FROM pedidos WHERE pedido_id = :pedido_id"),
            {"pedido_id": transaccion_id},
        )
    if resultado.rowcount == 0:
        raise HTTPException(status_code=404, detail="Transacción no encontrada.")
