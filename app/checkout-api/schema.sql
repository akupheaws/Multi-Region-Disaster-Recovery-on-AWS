DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'checkout_runtime') THEN
    CREATE ROLE checkout_runtime LOGIN;
  END IF;
END
$$;

CREATE SCHEMA IF NOT EXISTS checkout;
REVOKE ALL ON SCHEMA checkout FROM PUBLIC;
GRANT USAGE ON SCHEMA checkout TO checkout_runtime;

CREATE TABLE IF NOT EXISTS checkout.inventory (
  sku text PRIMARY KEY,
  stock integer NOT NULL CHECK (stock >= 0)
);

INSERT INTO checkout.inventory (sku, stock)
VALUES ('field-headphones', 5000), ('switch-keyboard', 5000), ('arc-mouse', 5000),
       ('pulse-speaker', 5000), ('link-dock', 5000), ('studio-desk-mat', 5000)
ON CONFLICT (sku) DO NOTHING;

CREATE TABLE IF NOT EXISTS checkout.orders (
  id uuid PRIMARY KEY,
  items jsonb NOT NULL,
  region text NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE OR REPLACE FUNCTION checkout.writer_ready()
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
  SELECT NOT pg_is_in_recovery() AND current_setting('transaction_read_only') = 'off'
$$;

CREATE OR REPLACE FUNCTION checkout.get_order(p_id uuid)
RETURNS SETOF checkout.orders
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog
AS $$
BEGIN
  IF NOT checkout.writer_ready() THEN
    RAISE EXCEPTION USING ERRCODE = '25006', MESSAGE = 'Checkout requires the current writer';
  END IF;
  RETURN QUERY SELECT o.* FROM checkout.orders AS o WHERE o.id = p_id;
END
$$;

CREATE OR REPLACE FUNCTION checkout.place_order(p_id uuid, p_items jsonb, p_region text)
RETURNS TABLE(id uuid, items jsonb, region text, recorded_at timestamptz, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  saved checkout.orders%ROWTYPE;
  line record;
BEGIN
  IF NOT checkout.writer_ready() THEN
    RAISE EXCEPTION USING ERRCODE = '25006', MESSAGE = 'Checkout requires the current writer';
  END IF;
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Expected an array of items';
  END IF;
  IF jsonb_array_length(p_items) NOT BETWEEN 1 AND 6
     OR (SELECT count(DISTINCT x.sku) FROM jsonb_to_recordset(p_items) AS x(sku text, quantity integer))
        <> jsonb_array_length(p_items) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Expected one to six distinct products';
  END IF;

  -- Serialize checkout retries by order ID. All carts lock inventory rows in SKU order.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_id::text, 0));
  SELECT o.* INTO saved FROM checkout.orders AS o WHERE o.id = p_id;
  IF FOUND THEN
    IF saved.items <> p_items THEN
      RAISE EXCEPTION USING ERRCODE = 'P2002', MESSAGE = 'Order ID already has a different cart';
    END IF;
    RETURN QUERY SELECT saved.id, saved.items, saved.region, saved.recorded_at, true;
    RETURN;
  END IF;

  FOR line IN
    SELECT x.* FROM jsonb_to_recordset(p_items) AS x(sku text, quantity integer)
    ORDER BY x.sku COLLATE "C"
  LOOP
    IF line.quantity IS NULL OR line.quantity NOT BETWEEN 1 AND 5 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid order quantity';
    END IF;
    UPDATE checkout.inventory AS i SET stock = i.stock - line.quantity
    WHERE i.sku = line.sku AND i.stock >= line.quantity;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2001', MESSAGE = 'Insufficient inventory';
    END IF;
  END LOOP;

  INSERT INTO checkout.orders VALUES (p_id, p_items, p_region, clock_timestamp()) RETURNING * INTO saved;
  RETURN QUERY SELECT saved.id, saved.items, saved.region, saved.recorded_at, false;
END
$$;

REVOKE ALL ON ALL TABLES IN SCHEMA checkout FROM PUBLIC, checkout_runtime;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA checkout FROM PUBLIC;
GRANT EXECUTE ON FUNCTION checkout.writer_ready(),
                          checkout.get_order(uuid),
                          checkout.place_order(uuid, jsonb, text)
TO checkout_runtime;
