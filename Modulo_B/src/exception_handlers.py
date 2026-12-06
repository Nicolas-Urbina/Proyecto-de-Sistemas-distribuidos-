import logging

from fastapi import Request, FastAPI
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from sqlalchemy.exc import OperationalError

logger = logging.getLogger(__name__)

def registrar_manejadores_excepciones(app: FastAPI) -> None:
    app.add_exception_handler(RequestValidationError, manejar_error_validacion)
    app.add_exception_handler(OperationalError, manejar_error_conexion_bd)
    app.add_exception_handler(Exception, manejar_error_interno)

async def manejar_error_validacion(
    request: Request, exc: RequestValidationError
) -> JSONResponse:
    detalles = [
        {
            "campo": ".".join(str(parte) for parte in error["loc"]),
            "mensaje": error["msg"],
        }
        for error in exc.errors()
    ]
    return JSONResponse(
        status_code=422,
        content={
            "error": "Solicitud inválida",
            "mensaje": "El payload no cumple con el formato requerido.",
            "detalles": detalles,
        },
    )

async def manejar_error_conexion_bd(
    request: Request, exc: OperationalError
) -> JSONResponse:
    logger.exception("No se pudo completar la operación con la base de datos")
    return JSONResponse(
        status_code=503,
        content={
            "error": "Base de datos no disponible",
            "mensaje": "No se puede procesar la solicitud en este momento.",
        },
        headers={"Retry-After": "5"},
    )

async def manejar_error_interno(request: Request, exc: Exception) -> JSONResponse:
    logger.exception("Error inesperado al procesar la solicitud")
    return JSONResponse(
        status_code=500,
        content={
            "error": "Error interno del servidor",
            "mensaje": "No se pudo procesar la solicitud.",
        },
    )

