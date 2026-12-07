FROM postgres:17

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-venv gcc libpq-dev \
    && python3 -m venv /opt/patroni \
    && /opt/patroni/bin/pip install --no-cache-dir "patroni[etcd3]==4.1.5" "psycopg2-binary>=2.9,<3" \
    && apt-get purge -y gcc libpq-dev \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/opt/patroni/bin:${PATH}"

COPY patroni.yml /etc/patroni.yml

COPY patroni-entrypoint.sh /usr/local/bin/patroni-entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/patroni-entrypoint.sh \
    && chmod 755 /usr/local/bin/patroni-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/patroni-entrypoint.sh"]
CMD ["patroni", "/etc/patroni.yml"]
