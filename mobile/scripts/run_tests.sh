#!/usr/bin/env bash

# Marina Hotel Mobile test runner
# Run from any directory: ./mobile/scripts/run_tests.sh [all|unit|widget|integration|performance|coverage|clean]

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

COVERAGE_DIR="coverage"
UNIT_TESTS="test/unit/"
WIDGET_TESTS="test/widget/"
INTEGRATION_TESTS="integration_test/"
PERFORMANCE_TESTS="test/performance/"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

print_header() {
  printf '%b\n' "${BLUE}============================================${NC}"
  printf '%b\n' "${BLUE}  Marina Hotel Mobile - Test Runner${NC}"
  printf '%b\n' "${BLUE}============================================${NC}"
  printf 'Project: %s\n\n' "$PROJECT_ROOT"
}

print_success() { printf '%b\n' "${GREEN}✓ $1${NC}"; }
print_error() { printf '%b\n' "${RED}✗ $1${NC}"; }
print_info() { printf '%b\n' "${BLUE}ℹ $1${NC}"; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

run_flutter_suite() {
  local test_path="$1"
  local log_file="$2"
  shift 2

  if [[ ! -d "$test_path" ]]; then
    print_error "Test directory not found: $test_path"
    return 1
  fi
  if ! command_exists flutter; then
    print_error 'Flutter CLI not found. Install Flutter 3.44.6+ and add it to PATH.'
    return 1
  fi

  print_info "Running Flutter tests in $test_path"
  flutter test "$test_path" --reporter compact "$@" 2>&1 | tee "$log_file"
  local test_status=${PIPESTATUS[0]}
  if [[ "$test_status" -eq 0 ]]; then
    print_success "Flutter tests passed: $test_path"
  else
    print_error "Flutter tests failed: $test_path (exit $test_status)"
  fi
  return "$test_status"
}

run_unit_tests() { run_flutter_suite "$UNIT_TESTS" test_results_unit.txt; }
run_widget_tests() { run_flutter_suite "$WIDGET_TESTS" test_results_widget.txt; }
run_performance_tests() {
  run_flutter_suite "$PERFORMANCE_TESTS" performance_report.txt
}

run_integration_tests() {
  if [[ ! -d "$INTEGRATION_TESTS" ]]; then
    print_error "Patrol integration directory not found: $INTEGRATION_TESTS"
    return 1
  fi
  if ! command_exists patrol; then
    print_error 'Patrol CLI not found. Install/activate patrol_cli and ensure patrol is on PATH.'
    return 1
  fi

  local -a test_files=()
  mapfile -t test_files < <(find "$INTEGRATION_TESTS" -type f -name '*.dart' | sort)
  if [[ "${#test_files[@]}" -eq 0 ]]; then
    print_error "No Patrol test files found under $INTEGRATION_TESTS"
    return 1
  fi

  local failed=0
  for test_file in "${test_files[@]}"; do
    local relative_file="${test_file#./}"
    local log_file="test_results_patrol_$(basename "${test_file%.dart}").txt"
    print_info "Running Patrol: $relative_file"
    PATROL_ANALYTICS_ENABLED=false patrol test \
      --target "$relative_file" \
      --exclude-tags skip-ci \
      --verbose 2>&1 | tee "$log_file"
    local test_status=${PIPESTATUS[0]}
    if [[ "$test_status" -ne 0 ]]; then
      print_error "Patrol failed: $relative_file (exit $test_status)"
      failed=1
    else
      print_success "Patrol passed: $relative_file"
    fi
  done
  return "$failed"
}

run_coverage_tests() {
  if ! command_exists flutter; then
    print_error 'Flutter CLI not found. Install Flutter 3.44.6+ and add it to PATH.'
    return 1
  fi

  print_info 'Running the Flutter test suite with coverage'
  flutter test test/ \
    --coverage \
    --concurrency=4 \
    --timeout=120s \
    --reporter compact 2>&1 | tee test_results_coverage.txt
  local test_status=${PIPESTATUS[0]}
  if [[ "$test_status" -eq 0 ]]; then
    print_success 'Flutter test suite passed with coverage'
  else
    print_error "Flutter test suite failed (exit $test_status)"
  fi
  return "$test_status"
}

generate_coverage_report() {
  local coverage_file="$COVERAGE_DIR/lcov.info"
  if [[ ! -f "$coverage_file" ]]; then
    print_error "Coverage file not found: $coverage_file"
    return 1
  fi

  if command_exists lcov; then
    local summary
    summary="$(lcov --summary "$coverage_file" 2>&1)"
    printf '%s\n' "$summary"
    local line_percent
    line_percent="$(printf '%s\n' "$summary" | sed -nE 's/.*lines[^:]*:[[:space:]]*([0-9]+([.][0-9]+)?)%.*/\1/p' | head -1)"
    if [[ -n "$line_percent" ]] && ! awk -v value="$line_percent" 'BEGIN { exit !(value >= 80) }'; then
      print_error "Line coverage is below 80% ($line_percent%)"
      return 1
    fi
  else
    print_info 'lcov is not installed; skipping summary and threshold check.'
  fi

  if command_exists genhtml; then
    genhtml "$coverage_file" --output-directory "$COVERAGE_DIR/html"
    print_success "HTML coverage report: $COVERAGE_DIR/html/index.html"
  else
    print_info 'genhtml is not installed; the lcov report remains available.'
  fi
  return 0
}

run_coverage() {
  run_coverage_tests || return $?
  generate_coverage_report
}

run_all_tests() {
  local failed=0
  run_coverage_tests || failed=1
  run_integration_tests || failed=1
  if [[ -f "$COVERAGE_DIR/lcov.info" ]]; then
    generate_coverage_report || failed=1
  fi

  if [[ "$failed" -eq 0 ]]; then
    print_success 'All Flutter and Patrol tests passed.'
    return 0
  fi
  print_error 'One or more test suites failed.'
  return 1
}

clean_artifacts() {
  rm -rf "$COVERAGE_DIR"
  rm -f test_results_*.txt performance_report.txt
  print_success 'Test artifacts cleaned.'
}

print_header
case "${1:-all}" in
  clean)
    clean_artifacts
    ;;
  unit)
    run_unit_tests
    ;;
  widget)
    run_widget_tests
    ;;
  integration)
    run_integration_tests
    ;;
  performance)
    run_performance_tests
    ;;
  coverage)
    run_coverage
    ;;
  all)
    run_all_tests
    ;;
  *)
    print_error "Unknown command: ${1:-}"
    print_info 'Available commands: all, unit, widget, integration, performance, coverage, clean'
    exit 2
    ;;
esac
