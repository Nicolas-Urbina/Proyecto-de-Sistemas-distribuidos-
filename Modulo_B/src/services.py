from datetime import datetime, timezone
import uuid
from sqlalchemy import text

from .payloads import PayloadPedido

def normalizar(valor: str) -> str:
    return valor.strip()

def obtener_pedido(connection, pedido_id: str):
    return connection.execute(
        text(
            """
            SELECT pedido_id, cliente, direccion, descripcion, repartidor,
                   estado, creado_en
            FROM pedidos
            WHERE pedido_id = :pedido_id
            """
        ),
        {"pedido_id": pedido_id},
    ).mappings().one_or_none()

def pedido_json(pedido) -> dict:
    resultado = {
        "pedido_id": str(pedido["pedido_id"]),
        "cliente": pedido["cliente"],
        "direccion": pedido["direccion"],
        "descripcion": pedido["descripcion"],
        "estado": pedido["estado"],
    }
    if pedido["repartidor"] is not None:
        resultado["repartidor"] = pedido["repartidor"]
    return resultado

def registrar_seguimiento(connection, pedido_id: str, estado: str, fecha: datetime):
    connection.execute(
        text(
            """
            INSERT INTO seguimiento (pedido_id, estado, fecha)
            VALUES (:pedido_id, :estado, :fecha)
            """
        ),
        {"pedido_id": pedido_id, "estado": estado, "fecha": fecha},
    )

def crear_pedido(connection, payload: PayloadPedido, pedido_id: str | None = None):
    pedido_id = pedido_id or str(uuid.uuid4())
    fecha = datetime.now(timezone.utc)
    connection.execute(
        text(
            """
            INSERT INTO pedidos (
                pedido_id, cliente, direccion, descripcion, estado, creado_en
            )
            VALUES (
                :pedido_id, :cliente, :direccion, :descripcion, 'pendiente', :creado_en
            )
            """
        ),
        {
            "pedido_id": pedido_id,
            "cliente": normalizar(payload.cliente),
            "direccion": normalizar(payload.direccion),
            "descripcion": normalizar(payload.descripcion),
            "creado_en": fecha,
        },
    )
    registrar_seguimiento(connection, pedido_id, "pendiente", fecha)
    return obtener_pedido(connection, pedido_id)
