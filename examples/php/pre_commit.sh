#!/bin/bash

set -e

npx skir format
npx skir gen
composer dump-autoload
vendor/bin/phpstan analyse --memory-limit=1G
php snippets.php
