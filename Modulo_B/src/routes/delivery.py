from fastapi import APIRouter, HTTPException
from sqlalchemy import text
from datetime import datetime, timezone

from ..config import engine, ESTADOS_VALIDOS, TRANSICIONES_VALIDAS
from ..payloads import PayloadAsignacion, PayloadEstado
from ..services import normalizar, registrar_seguimiento

router = APIRouter()

@router.post("/entregas/asignar", status_code=201)
def asignar_repartidor(payload: PayloadAsignacion):
    pedido_id = normalizar(payload.pedido_id)
    repartidor = normalizar(payload.repartidor)
    with engine.begin() as connection:
        pedido = connection.execute(
            text(
                """
                SELECT pedido_id, cliente, direccion, descripcion, repartidor,
                       estado, creado_en
                FROM pedidos
                WHERE pedido_id = :pedido_id
                FOR UPDATE
                """
            ),
            {"pedido_id": pedido_id},
        ).mappings().one_or_none()
        if pedido is None:
            raise HTTPException(status_code=404, detail="Pedido no encontrado.")
        if pedido["estado"] not in {"pendiente", "asignada"}:
            raise HTTPException(
                status_code=409,
                detail="Solo se pueden asignar o cambiar repartidores a pedidos pendientes o asignados.",
            )

        reasignado = pedido["estado"] == "asignada"
        fecha = datetime.now(timezone.utc)
        if reasignado:
            connection.execute(
                text(
                    """
                    UPDATE pedidos
                    SET repartidor = :repartidor
                    WHERE pedido_id = :pedido_id
                    """
                ),
                {"pedido_id": pedido_id, "repartidor": repartidor},
            )
        else:
            connection.execute(
                text(
                    """
                    UPDATE pedidos
                    SET repartidor = :repartidor, estado = 'asignada'
                    WHERE pedido_id = :pedido_id
                    """
                ),
                {"pedido_id": pedido_id, "repartidor": repartidor},
            )
            registrar_seguimiento(connection, pedido_id, "asignada", fecha)
        return {
            "pedido_id": pedido_id,
            "repartidor": repartidor,
            "estado": pedido["estado"] if reasignado else "asignada",
            "reasignado": reasignado,
        }

@router.patch("/entregas/{pedido_id}/estado")
def actualizar_estado(pedido_id: str, payload: PayloadEstado):
    pedido_id = normalizar(pedido_id)
    nuevo_estado = normalizar(payload.estado).lower()
    if nuevo_estado not in ESTADOS_VALIDOS:
        raise HTTPException(
            status_code=422,
            detail=f"Estado inválido. Valores permitidos: {', '.join(sorted(ESTADOS_VALIDOS))}.",
        )

    with engine.begin() as connection:
        pedido = connection.execute(
            text(
                "SELECT estado FROM pedidos WHERE pedido_id = :pedido_id FOR UPDATE"
            ),
            {"pedido_id": pedido_id},
        ).mappings().one_or_none()
        if pedido is None:
            raise HTTPException(status_code=404, detail="Pedido no encontrado.")
        if nuevo_estado not in TRANSICIONES_VALIDAS[pedido["estado"]]:
            raise HTTPException(
                status_code=409,
                detail=f"No se puede cambiar de '{pedido['estado']}' a '{nuevo_estado}'.",
            )

        fecha = datetime.now(timezone.utc)
        connection.execute(
            text(
                "UPDATE pedidos SET estado = :estado WHERE pedido_id = :pedido_id"
            ),
            {"pedido_id": pedido_id, "estado": nuevo_estado},
        )
        registrar_seguimiento(connection, pedido_id, nuevo_estado, fecha)
        return {"pedido_id": pedido_id, "estado": nuevo_estado}
