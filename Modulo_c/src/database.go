package main

import (
	"context"
	"fmt"
	"time"

	"go.mongodb.org/mongo-driver/mongo"
	"go.mongodb.org/mongo-driver/mongo/options"
)

var (
	coleccionAuditoria *mongo.Collection
	clienteMongo       *mongo.Client
)

func conectarMongo(urlMongo, nombreDB string) {
	// Conectar a MongoDB con timeout de 5 segundos.
	contexto, cancelar := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancelar()

	cliente, errorConexion := mongo.Connect(contexto, options.Client().ApplyURI(urlMongo))
	if errorConexion != nil {
		fmt.Println("[AVISO] No se pudo conectar a MongoDB:", errorConexion)
		return
	}

	errorPing := cliente.Ping(contexto, nil)
	if errorPing != nil {
		fmt.Println("[AVISO] MongoDB no respondió al ping:", errorPing)
		return
	}

	fmt.Println("[OK] Conectado exitosamente a MongoDB en:", urlMongo)
	clienteMongo = cliente
	coleccionAuditoria = cliente.Database(nombreDB).Collection("historial_transacciones")
}
