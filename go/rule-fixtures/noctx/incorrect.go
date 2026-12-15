// Package status is a noctx fixture: it sends a request no context can cancel.
package status

import (
	"fmt"
	"net/http"
)

// HealthURL is the endpoint Code asks.
const HealthURL = "https://example.com/health"

// Code fetches HealthURL and returns the response's status code.
func Code() (int, error) {
	resp, err := http.Get(HealthURL)
	if err != nil {
		return 0, fmt.Errorf("get %s: %w", HealthURL, err)
	}

	err = resp.Body.Close()
	if err != nil {
		return 0, fmt.Errorf("close %s: %w", HealthURL, err)
	}

	return resp.StatusCode, nil
}
