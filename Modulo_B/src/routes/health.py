import socket

from fastapi import APIRouter
from fastapi.responses import JSONResponse
from sqlalchemy import text
from sqlalchemy.exc import SQLAlchemyError

from ..config import engine

router = APIRouter()

@router.get("/health")
def verificar_estado():
    instance_id = socket.gethostname()
    try:
        with engine.connect() as connection:
            connection.execute(text("SELECT 1"))
    except SQLAlchemyError:
        return JSONResponse(
            status_code=503,
            content={"estado": "degradado", "instance_id": instance_id},
        )
    return {"estado": "ok", "instance_id": instance_id}

@router.get("/bd/listo")
def verificar_disponibilidad_bd():
    with engine.connect() as connection:
        connection.execute(text("SELECT 1"))
    return {"estado": "listo", "base_de_datos": "disponible"}