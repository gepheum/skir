#!/bin/bash

set -e

npx skir format
npx skir gen
vendor/bin/phpstan analyse --memory-limit=1G
php snippets.php
vendor/bin/phpunit
