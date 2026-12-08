FROM python:3.12-alpine

WORKDIR /app
COPY monitor.py .

USER 10001:10001
EXPOSE 9000
CMD ["python", "-u", "monitor.py"]
