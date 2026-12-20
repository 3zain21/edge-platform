FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
WORKDIR /app
# Dependencies first: this layer is reused when only the code changes
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY consumer.py .
# Run as a normal user, not root
RUN useradd --uid 1000 --no-create-home app
USER app
CMD ["python", "consumer.py"]
