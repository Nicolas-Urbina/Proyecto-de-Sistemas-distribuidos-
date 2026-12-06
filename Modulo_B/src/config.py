import os

from sqlalchemy import create_engine

ESTADOS_VALIDOS = {"pendiente", "asignada", "en_camino", "entregada", "cancelada"}
TRANSICIONES_VALIDAS = {
    "pendiente": {"asignada", "cancelada"},
    "asignada": {"en_camino", "cancelada"},
    "en_camino": {"entregada", "cancelada"},
    "entregada": set(),
    "cancelada": set(),
}

database_url = os.environ["DATABASE_URL"].replace(
    "postgresql://", "postgresql+psycopg2://", 1
)

engine = create_engine(database_url, pool_pre_ping=True)