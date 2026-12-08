package main

import (
	"context"
	"fmt"
	"hash/fnv"
	"time"

	"go.mongodb.org/mongo-driver/bson"
	"go.mongodb.org/mongo-driver/mongo"
	"go.mongodb.org/mongo-driver/mongo/options"
)

var (
	coleccionesAuditoria []*mongo.Collection
	clientesMongo        []*mongo.Client
	clientesMongoEstado  []*mongo.Client
)

func conectarMongo(uris []string, nombreDB string) error {
	if len(uris) == 0 {
		return fmt.Errorf("no se configuraron conexiones de MongoDB")
	}

	conectados := make([]*mongo.Client, 0, len(uris))
	colecciones := make([]*mongo.Collection, 0, len(uris))
	for indice, uri := range uris {
		contexto, cancelar := context.WithTimeout(context.Background(), 10*time.Second)
		cliente, err := mongo.Connect(
			contexto,
			options.Client().
				ApplyURI(uri).
				SetServerSelectionTimeout(5*time.Second),
		)
		if err == nil {
			err = cliente.Ping(contexto, nil)
		}
		coleccion := (*mongo.Collection)(nil)
		if err == nil {
			coleccion = cliente.Database(nombreDB).Collection("historial_transacciones")
			_, err = coleccion.Indexes().CreateOne(contexto, mongo.IndexModel{
				Keys: bson.D{{Key: "transaccion_id", Value: 1}},
			})
			if err == nil {
				conectados = append(conectados, cliente)
				colecciones = append(colecciones, coleccion)
			}
		}
		cancelar()

		if err != nil {
			if cliente != nil {
				contextoCierre, cancelarCierre := context.WithTimeout(context.Background(), 2*time.Second)
				_ = cliente.Disconnect(contextoCierre)
				cancelarCierre()
			}
			for _, clienteConectado := range conectados {
				contextoCierre, cancelarCierre := context.WithTimeout(context.Background(), 2*time.Second)
				_ = clienteConectado.Disconnect(contextoCierre)
				cancelarCierre()
			}
			return fmt.Errorf("no se pudo inicializar el shard lógico %d de MongoDB: %w", indice, err)
		}
	}

	clientesMongo = conectados
	coleccionesAuditoria = colecciones
	fmt.Printf("[OK] Conectado a %d shards lógicos de MongoDB.\n", len(clientesMongo))
	return nil
}

func conectarMongoEstado(uris []string) error {
	if len(uris) != 2 {
		return fmt.Errorf("se requieren conexiones de monitoreo para ambos Replica Sets")
	}

	conectados := make([]*mongo.Client, 0, len(uris))
	for indice, uri := range uris {
		contexto, cancelar := context.WithTimeout(context.Background(), 8*time.Second)
		cliente, err := mongo.Connect(
			contexto,
			options.Client().
				ApplyURI(uri).
				SetServerSelectionTimeout(5*time.Second),
		)
		if err == nil {
			err = cliente.Ping(contexto, nil)
		}
		cancelar()

		if err != nil {
			if cliente != nil {
				contextoCierre, cancelarCierre := context.WithTimeout(context.Background(), 2*time.Second)
				_ = cliente.Disconnect(contextoCierre)
				cancelarCierre()
			}
			for _, clienteConectado := range conectados {
				contextoCierre, cancelarCierre := context.WithTimeout(context.Background(), 2*time.Second)
				_ = clienteConectado.Disconnect(contextoCierre)
				cancelarCierre()
			}
			return fmt.Errorf("no se pudo inicializar la conexión de monitoreo del Replica Set %d: %w", indice, err)
		}
		conectados = append(conectados, cliente)
	}
	clientesMongoEstado = conectados
	return nil
}

func indiceParticionAuditoria(transaccionID string, cantidad int) int {
	if cantidad <= 0 {
		return -1
	}
	hasher := fnv.New32a()
	_, _ = hasher.Write([]byte(transaccionID))
	return int(hasher.Sum32() % uint32(cantidad))
}

func coleccionParaTransaccion(transaccionID string) *mongo.Collection {
	indice := indiceParticionAuditoria(transaccionID, len(coleccionesAuditoria))
	if indice < 0 {
		return nil
	}
	return coleccionesAuditoria[indice]
}
