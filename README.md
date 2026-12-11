# Measuring congestion from a Google travel time matrix

An interactive worked example of the two-scenario method (Cohen & Gil, 2020): every
origin–destination pair of eight vertices in a bounding box is queried at a peak and at a
free-flow departure time, and the ratio of the two travel times gives a travel time index
(TTI) for each pair and each origin.

## Code

The page includes two scripts that run the method for a real study area, each shown in
full with buttons to copy it or download it:

- `od_congestion.R` — settings in a `config` list at the top; needs `httr2` and
  `jsonlite` (`ggplot2` for the optional map); returns the results as data frames.
- `od_congestion.py` — settings as command-line options; needs only Python 3.9 or later
  (`matplotlib` for the optional map, `tzdata` on Windows).

Both place vertices in a bounding box, query every pair at a peak and a free-flow
departure time through the Google Routes API (`computeRouteMatrix`), and compute the
delay, TTI, CI and log index for each pair and each origin. They write the same files and,
run on the same simulated vertices, give identical values. Both can run with synthetic
travel times, without an API key. The page compares them in detail.


Input columns:

| File | Required columns | Optional |
|---|---|---|
| `vertices.csv` | `id`, `lon`, `lat` | — |
| `pairs.csv` | `origin`, `destination`, `t_peak_min`, `t_free_min` | `valid`, `distance_km` |

Rows with `valid` = `FALSE`, a missing time, or `origin` equal to `destination` are left out.
The matrix is drawn for up to 16 vertices; larger data sets show the map and the table only.## Note on the example

The vertex coordinates are illustrative and the travel times are simulated, not Google
output: free-flow time is 1.5 minutes of start and end time plus road distance
(1.35 × straight-line) at 40 km/h, and the peak slows the moving part of a trip more for
routes passing near the centre.


## References

- Cohen, J., & Gil, J. (2020). Mapping the spatial distribution of the effects of urban
  traffic congestion: methodological exploration using web based services. *IOP Conference
  Series: Earth and Environmental Science*, 588(3), 032059.
  https://doi.org/10.1088/1755-1315/588/3/032059
- Wang, F., & Xu, Y. (2011). Estimating O–D travel time matrix by Google Maps API:
  implementation, advantages, and implications. *Annals of GIS*, 17(4), 199–209.
  https://doi.org/10.1080/19475683.2011.625977
- Google Routes API, `computeRouteMatrix`:
  https://developers.google.com/maps/documentation/routes/compute_route_matrix
