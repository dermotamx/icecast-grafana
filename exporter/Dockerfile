FROM python:3.12-slim
WORKDIR /app
RUN pip install --no-cache-dir requests prometheus-client
COPY exporter.py .
USER nobody
EXPOSE 9146
CMD ["python", "-u", "exporter.py"]
