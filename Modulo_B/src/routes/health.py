from fastapi import APIRouter
from sqlalchemy import text

from ..config import engine

router = APIRouter()

@router.get("/bd/listo")
def verificar_disponibilidad_bd():
    with engine.connect() as connection:
        connection.execute(text("SELECT 1"))
    return {"estado": "listo", "base_de_datos": "disponible"}