# Kafka Connect image with Debezium's Postgres source connector (already bundled in the
# debezium/connect base image) plus the Confluent JDBC sink connector, for the fpl-postgres ->
# Kafka -> fpl-postgres-sink CDC pipeline.
#
# The base image doesn't ship the confluent-hub CLI, so the JDBC sink connector is fetched
# directly from the same static archive confluent-hub itself would download.
FROM alpine:3.20 AS jdbc-plugin
RUN apk add --no-cache curl unzip \
    && curl -fsSL -o /tmp/kafka-connect-jdbc.zip \
        https://hub-downloads.confluent.io/api/plugins/confluentinc/kafka-connect-jdbc/versions/10.7.4/confluentinc-kafka-connect-jdbc-10.7.4.zip \
    && unzip -q /tmp/kafka-connect-jdbc.zip -d /tmp/extracted \
    && mkdir -p /plugin \
    && mv /tmp/extracted/confluentinc-kafka-connect-jdbc-10.7.4/lib/* /plugin/ \
    && curl -fsSL -o /plugin/postgresql-42.7.4.jar \
        https://repo1.maven.org/maven2/org/postgresql/postgresql/42.7.4/postgresql-42.7.4.jar

FROM debezium/connect:2.7.3.Final
USER root
COPY --from=jdbc-plugin /plugin /kafka/connect/kafka-connect-jdbc
USER kafka
