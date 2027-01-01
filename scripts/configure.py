"""Validate a nonsecret, build-time destination before signing."""
import ipaddress
import json
from pathlib import Path
import re
import sys


def validate(config):
    if not isinstance(config, dict) or set(config) - {'readerUsername'} != {'hostname', 'address', 'port', 'username'}:
        raise ValueError
    host = config['hostname']
    if not isinstance(host, str) or len(host) > 253 or not all(
            re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', label)
            for label in host.split('.')):
        raise ValueError
    if type(config['port']) is not int or not 1 <= config['port'] <= 65535:
        raise ValueError
    if not isinstance(config['address'], str) or '%' in config['address']:
        raise ValueError
    ipaddress.ip_address(config['address'])
    if not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', config['username']):
        raise ValueError
    reader = config.get('readerUsername', 'metadata-reader')
    if not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', reader) or reader.lower() == config['username'].lower():
        raise ValueError
    return config


if __name__ == '__main__':
    try:
        print(json.dumps(validate(json.loads(Path(sys.argv[1]).read_text()))))
    except (OSError, ValueError, TypeError, IndexError):
        sys.exit('Invalid endpoint. See endpoint.example.json for the required fields.')
