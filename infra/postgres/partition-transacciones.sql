\set ON_ERROR_STOP on

BEGIN;

LOCK TABLE public.transacciones IN ACCESS EXCLUSIVE MODE;

DO $guard$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM pg_partitioned_table
        WHERE partrelid = 'public.transacciones'::regclass
    ) THEN
        RAISE EXCEPTION 'transacciones is already partitioned';
    END IF;

    IF to_regclass('public.transacciones_partitioned') IS NOT NULL
       OR to_regclass('public.transacciones_id_registry') IS NOT NULL
       OR to_regclass('public.transacciones_legacy') IS NOT NULL THEN
        RAISE EXCEPTION 'partition migration objects already exist; inspect before retrying';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE contype = 'f'
          AND (
              conrelid = 'public.transacciones'::regclass
              OR confrelid = 'public.transacciones'::regclass
          )
    ) THEN
        RAISE EXCEPTION 'transacciones has foreign-key dependencies; migration is unsafe';
    END IF;
END;
$guard$;

CREATE TABLE public.transacciones_id_registry (
    transaccion_id UUID PRIMARY KEY,
    marca_de_tiempo TIMESTAMPTZ NOT NULL
);

CREATE TABLE public.transacciones_partitioned (
    transaccion_id UUID NOT NULL,
    estado TEXT NOT NULL,
    marca_de_tiempo TIMESTAMPTZ NOT NULL,
    CONSTRAINT transacciones_partitioned_pkey
        PRIMARY KEY (transaccion_id, marca_de_tiempo)
) PARTITION BY RANGE (marca_de_tiempo);

DO $partitions$
DECLARE
    oldest_date DATE;
    newest_date DATE;
    first_month DATE;
    last_month DATE;
    month_start DATE;
    partition_name TEXT;
    lower_bound TIMESTAMPTZ;
    upper_bound TIMESTAMPTZ;
BEGIN
    SELECT min(marca_de_tiempo)::date, max(marca_de_tiempo)::date
    INTO oldest_date, newest_date
    FROM public.transacciones;

    first_month := date_trunc('month', COALESCE(oldest_date, CURRENT_DATE))::date;
    last_month := GREATEST(
        date_trunc('month', COALESCE(newest_date, CURRENT_DATE))::date,
        (date_trunc('month', CURRENT_DATE)::date + INTERVAL '12 months')::date
    );
    month_start := first_month;

    WHILE month_start <= last_month LOOP
        partition_name := format('transacciones_%s', to_char(month_start, 'YYYY_MM'));
        lower_bound := month_start::timestamp AT TIME ZONE 'UTC';
        upper_bound := (month_start + INTERVAL '1 month')::timestamp AT TIME ZONE 'UTC';

        EXECUTE format(
            'CREATE TABLE public.%I PARTITION OF public.transacciones_partitioned
             FOR VALUES FROM (%L) TO (%L)',
            partition_name,
            lower_bound,
            upper_bound
        );

        month_start := (month_start + INTERVAL '1 month')::date;
    END LOOP;
END;
$partitions$;

CREATE TABLE public.transacciones_partitioned_default
    PARTITION OF public.transacciones_partitioned DEFAULT;

CREATE INDEX transacciones_partitioned_transaccion_id_idx
    ON public.transacciones_partitioned (transaccion_id);

CREATE FUNCTION public.register_transaccion_id()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $function$
BEGIN
    INSERT INTO public.transacciones_id_registry (transaccion_id, marca_de_tiempo)
    VALUES (NEW.transaccion_id, NEW.marca_de_tiempo);
    RETURN NEW;
END;
$function$;

CREATE TRIGGER transacciones_register_id
    AFTER INSERT ON public.transacciones_partitioned
    FOR EACH ROW
    EXECUTE FUNCTION public.register_transaccion_id();

INSERT INTO public.transacciones_partitioned (
    transaccion_id,
    estado,
    marca_de_tiempo
)
SELECT transaccion_id, estado, marca_de_tiempo
FROM public.transacciones
ORDER BY marca_de_tiempo, transaccion_id;

DO $verify$
BEGIN
    IF (SELECT count(*) FROM public.transacciones)
       <> (SELECT count(*) FROM public.transacciones_partitioned) THEN
        RAISE EXCEPTION 'row count changed while copying transacciones';
    END IF;

    IF (SELECT count(*) FROM public.transacciones_partitioned)
       <> (SELECT count(*) FROM public.transacciones_id_registry) THEN
        RAISE EXCEPTION 'UUID registry count does not match transacciones';
    END IF;

    IF EXISTS (
        SELECT transaccion_id, estado, marca_de_tiempo
        FROM public.transacciones
        EXCEPT
        SELECT transaccion_id, estado, marca_de_tiempo
        FROM public.transacciones_partitioned
    ) OR EXISTS (
        SELECT transaccion_id, estado, marca_de_tiempo
        FROM public.transacciones_partitioned
        EXCEPT
        SELECT transaccion_id, estado, marca_de_tiempo
        FROM public.transacciones
    ) THEN
        RAISE EXCEPTION 'row contents changed while copying transacciones';
    END IF;
END;
$verify$;

ALTER TABLE public.transacciones RENAME TO transacciones_legacy;
ALTER TABLE public.transacciones_legacy
    RENAME CONSTRAINT transacciones_pkey TO transacciones_legacy_pkey;
ALTER TABLE public.transacciones_partitioned RENAME TO transacciones;
ALTER TABLE public.transacciones
    RENAME CONSTRAINT transacciones_partitioned_pkey TO transacciones_pkey;
ALTER INDEX public.transacciones_partitioned_transaccion_id_idx
    RENAME TO transacciones_transaccion_id_idx;

ALTER TABLE public.transacciones_id_registry
    ADD CONSTRAINT transacciones_id_registry_partition_fk
    FOREIGN KEY (transaccion_id, marca_de_tiempo)
    REFERENCES public.transacciones (transaccion_id, marca_de_tiempo)
    ON DELETE CASCADE;

COMMIT;
