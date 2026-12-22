// Package status is a noctx fixture: it sends a request ctx can cancel.
package status

import (
	"context"
	"fmt"
	"net/http"
)

// Code fetches url and returns the response's status code.
func Code(ctx context.Context, url string) (int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, http.NoBody)
	if err != nil {
		return 0, fmt.Errorf("request %s: %w", url, err)
	}

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, fmt.Errorf("get %s: %w", url, err)
	}

	err = resp.Body.Close()
	if err != nil {
		return 0, fmt.Errorf("close %s: %w", url, err)
	}

	return resp.StatusCode, nil
}
