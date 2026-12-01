# Squad-builder API image. Needs the project's own top-level requirements.txt (pulp,
# psycopg2-binary, python-dotenv) because api.py imports scripts/optimizer/optimize_squad.py
# for its shared constraints (SQUAD_SIZE etc.) - not because it runs the solver itself -
# plus its own requirements.txt (fastapi, uvicorn).
FROM python:3.12-slim

WORKDIR /opt/project
COPY requirements.txt /tmp/requirements.txt
COPY scripts/squad_builder/requirements.txt /tmp/squad_builder_requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt -r /tmp/squad_builder_requirements.txt

COPY scripts /opt/project/scripts

EXPOSE 8090
CMD ["python", "scripts/squad_builder/api.py"]
