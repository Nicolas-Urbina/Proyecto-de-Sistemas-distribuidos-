from fastapi import APIRouter, HTTPException
from sqlalchemy import text

from ..payloads import PayloadPedido
from ..services import pedido_json, crear_pedido, normalizar, obtener_pedido
from ..config import engine

router = APIRouter()

@router.post("/pedidos", status_code=201)
def crear_pedido_endpoint(payload: PayloadPedido):
    with engine.begin() as connection:
        pedido = crear_pedido(connection, payload)
        return pedido_json(pedido)

@router.get("/pedidos")
def consultar_pedidos():
    with engine.connect() as connection:
        pedidos = connection.execute(
            text(
                """
                SELECT pedido_id, cliente, direccion, descripcion, repartidor,
                       estado, creado_en
                FROM pedidos
                ORDER BY creado_en DESC
                """
            )
        ).mappings().all()
    return {"pedidos": [pedido_json(pedido) for pedido in pedidos]}

@router.get("/pedidos/{pedido_id}/seguimiento")
def consultar_seguimiento(pedido_id: str):
    pedido_id = normalizar(pedido_id)
    with engine.connect() as connection:
        pedido = obtener_pedido(connection, pedido_id)
        if pedido is None:
            raise HTTPException(status_code=404, detail="Pedido no encontrado.")
        historial = connection.execute(
            text(
                """
                SELECT estado, fecha
                FROM seguimiento
                WHERE pedido_id = :pedido_id
                ORDER BY fecha ASC, seguimiento_id ASC
                """
            ),
            {"pedido_id": pedido_id},
        ).mappings().all()

    return {
        "pedido_id": pedido_id,
        "estado_actual": pedido["estado"],
        "historial": [
            {"estado": item["estado"], "fecha": item["fecha"].isoformat()}
            for item in historial
        ],
    }

