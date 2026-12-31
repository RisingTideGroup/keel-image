// Package registryauth is the authenticating HTTP transport from
// github.com/rusenask/docker-registry-client (commit 049272422097), copied so
// that Keel no longer depends on github.com/docker/distribution. See LICENSE.
package registryauth

import (
	"net/http"
)

/*
 * Given an existing http.RoundTripper such as http.DefaultTransport, build the
 * transport stack necessary to authenticate to the Docker registry API. This
 * adds in support for OAuth bearer tokens and HTTP Basic auth, and sets up
 * error handling this library relies on.
 */
func WrapTransport(transport *http.Transport, url, username, password string) http.RoundTripper {
	tokenTransport := &TokenTransport{
		Transport: transport,
		Username:  username,
		Password:  password,
		Client: &http.Client{
			Transport: transport,
		}, // client to retrieve tokens
	}
	basicAuthTransport := &BasicTransport{
		Transport: tokenTransport,
		URL:       url,
		Username:  username,
		Password:  password,
	}
	errorTransport := &ErrorTransport{
		Transport: basicAuthTransport,
	}
	return errorTransport
}
