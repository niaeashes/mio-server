FROM python:3.12-slim
RUN pip install --no-cache-dir "trafilatura==2.0.0"
RUN useradd --create-home --uid 10001 fetcher
COPY fetch.py /app/fetch.py
USER fetcher
ENTRYPOINT ["python", "-I", "/app/fetch.py"]
