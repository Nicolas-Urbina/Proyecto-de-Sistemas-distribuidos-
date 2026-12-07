import os
import time

import psycopg2
from sqlalchemy import create_engine, event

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
MAX_CONNECT_ATTEMPTS = 9

engine = create_engine(
    database_url,
    pool_pre_ping=True,
    connect_args={"connect_timeout": 2},
)


@event.listens_for(engine, "do_connect")
def reintentar_conexion(dialect, connection_record, cargs, cparams):
    for intento in range(MAX_CONNECT_ATTEMPTS):
        try:
            return dialect.connect(*cargs, **cparams)
        except psycopg2.OperationalError:
            if intento == MAX_CONNECT_ATTEMPTS - 1:
                raise
            time.sleep(min(0.25 * (2**intento), 1.0))
