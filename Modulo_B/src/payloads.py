from pydantic import BaseModel, Field

class PayloadTransaccion(BaseModel):
    monto: int
    moneda: str
    cuenta_origen: str
    cuenta_destino: str
    descripcion: str = ""


class RespuestaTransaccion(BaseModel):
    transaccion_id: str
    estado: str
    marca_de_tiempo: str


class PayloadPedido(BaseModel):
    cliente: str = Field(min_length=1)
    direccion: str = Field(min_length=1)
    descripcion: str = Field(min_length=1)


class PayloadAsignacion(BaseModel):
    pedido_id: str = Field(min_length=1)
    repartidor: str = Field(min_length=1)


class PayloadEstado(BaseModel):
    estado: str = Field(min_length=1)